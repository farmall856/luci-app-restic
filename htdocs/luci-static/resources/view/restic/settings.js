'use strict';
'require view';
'require form';
'require uci';
'require ui';
'require fs';

/*
 * Settings: everything that ends up in /etc/config/restic.
 *
 * Credentials are deliberately absent from this form. /etc/config/* is world-readable and
 * is included verbatim in the archive that LuCI's own "Backup / Flash Firmware" page hands
 * to a browser, so an S3 key typed here would be exported on every config download. The
 * form takes the PATH to a root-only file instead, and shows whether that file is currently
 * readable -- which is the part a user actually needs feedback on.
 */

return view.extend({
	load: function() {
		return Promise.all([
			uci.load('restic'),
			/* Probing the credential files at render time turns "why does it say wrong
			 * password" into something the page can answer before a job is ever run. */
			fs.stat('/etc/restic').catch(function() { return null; })
		]);
	},

	render: function() {
		var m, s, o;

		m = new form.Map('restic', _('Restic Backup'),
			_('restic is a deduplicating, encrypted backup program. Each snapshot is a complete restorable image while only changed data is uploaded, so a later run can never damage an earlier snapshot.'));

		/* ---- globals ---------------------------------------------------------------- */

		s = m.section(form.NamedSection, 'globals', 'restic', _('Repository'));
		s.addremove = false;

		o = s.option(form.Flag, 'enabled', _('Enabled'),
			_('Starts and stops this package\'s own backup scheduler: its own crond reads the schedules below from /etc/restic/crontabs/root, never the system crontab at /etc/crontabs/root. Turning it off stops the scheduler and removes it from the boot sequence; it does not delete any configuration or any snapshot.'));
		o.rmempty = false;

		o = s.option(form.Value, 'repository', _('Repository'),
			_('Any repository string restic understands: <code>s3:https://HOST/BUCKET</code>, <code>b2:BUCKET</code>, <code>sftp:user@host:/path</code>, <code>rest:https://host/</code>, or a local path.'));
		o.placeholder = 's3:https://s3.example.com/my-bucket';
		o.rmempty = false;

		o = s.option(form.Value, 'password_file', _('Password file'),
			_('Path to a root-owned 0600 file holding the repository password on a single line, and nothing else — restic reads the whole file, so a comment in it becomes part of the password. <strong>This value cannot be recovered from the backup it protects.</strong> Store a copy somewhere outside this device before the first run: without it every snapshot is permanently unreadable.'));
		o.default = '/etc/restic/password';
		o.rmempty = false;

		o = s.option(form.Value, 'env_file', _('Credentials file'),
			_('Path to a root-owned 0600 file of <code>KEY=value</code> lines giving the backend credentials — <code>AWS_ACCESS_KEY_ID</code> and <code>AWS_SECRET_ACCESS_KEY</code> for S3 and Cloudflare R2, <code>B2_ACCOUNT_ID</code> and <code>B2_ACCOUNT_KEY</code> for Backblaze. Leave empty for a local or SFTP repository, which needs none.'));
		o.default = '/etc/restic/env';

		o = s.option(form.Value, 'cache_dir', _('Cache directory'),
			_("restic's cache holds the index of every snapshot and grows without bound. On most routers the overlay is a small flash partition, so point this at external storage. Leaving it empty makes restic run <em>uncached</em>, re-fetching the whole index on every run — correct, but slow and expensive against a metered backend."));
		o.placeholder = '/tmp/restic-cache';

		o = s.option(form.Value, 'notify_command', _('Notify command'),
			_('Optional. Run after every job as <code>&lt;command&gt; &lt;backup|check&gt; &lt;ok|fail&gt; &lt;message&gt;</code>, so results can reach whatever already monitors this network. The value is executed by <code>sh -c</code> with those three words appended as <code>$1</code> (action), <code>$2</code> (status) and <code>$3</code> (message): a command that does not read them receives them as extra arguments, so use a script of its own or the <code>sh -c</code> form shown in the placeholder. Its failure is logged and never fails the job it reports on.'));
		o.placeholder = 'sh -c \'printf "%s" "$3" | curl -fsS -d @- https://ntfy.sh/topic\' _';

		/* ---- backup jobs ------------------------------------------------------------- */

		s = m.section(form.GridSection, 'job', _('Backup jobs'),
			_('Each job is one <code>restic backup</code> invocation on its own schedule. Most installations need exactly one.'));
		s.addremove = true;
		s.anonymous = false;
		s.nodescriptions = true;

		o = s.option(form.Flag, 'enabled', _('Enabled'));
		o.editable = true;
		o.default = '1';

		o = s.option(form.DynamicList, 'path', _('Paths'),
			_('Directories and files to back up.'));
		o.placeholder = '/etc';
		o.rmempty = false;

		o = s.option(form.DynamicList, 'exclude', _('Excludes'),
			_('Glob patterns to skip. <strong>Exclude the directory holding the password and credentials files</strong> — a copy of them inside the repository they unlock restores nothing and puts the backend key into a snapshot. Patterns containing spaces are not supported.'));
		o.placeholder = '/etc/restic';
		o.modalonly = true;

		o = s.option(form.Flag, 'exclude_caches', _('Skip cache directories'),
			_('Honour <code>CACHEDIR.TAG</code> markers, the convention programs use to say "this directory is regenerable".'));
		o.default = '1';
		o.modalonly = true;

		o = s.option(form.Value, 'pre_command', _('Pre-backup command'),
			_('Optional. Runs before <code>restic backup</code>, and <strong>its failure aborts the job</strong> — the opposite of the notify command, deliberately. Use it to stage data that cannot be copied safely while live, and point one of the paths above at wherever it writes. The canonical case is a live SQLite database: <code>sqlite3 db ".backup /srv/stage/db.sqlite"</code>, because a mid-write copy can capture a torn page and restore as a corrupt database. A backup that ran without that dump would look complete and be wrong.'));
		o.placeholder = '/usr/local/bin/stage-my-data';
		o.modalonly = true;

		o = s.option(form.Value, 'tag', _('Tag'),
			_('Applied to every snapshot this job creates, so snapshots from different jobs stay distinguishable in the list.'));
		o.modalonly = true;

		o = s.option(form.Value, 'schedule', _('Schedule'),
			_('Crontab expression, in the router local time. Written to this package&#39;s own crontab at <code>/etc/restic/crontabs/root</code>, run by its own scheduler. The system crontab at <code>/etc/crontabs/root</code> is never modified.'));
		o.placeholder = '30 2 * * *';

		/* Retention. Every field is deliberately optional and empty means "do not apply
		 * this class", NOT "keep none of this class" -- `restic forget` with an empty
		 * policy deletes every snapshot, so the runner skips forget entirely when nothing
		 * is set rather than passing an empty policy through. */
		[
			[ 'keep_last',    _('Keep last'),         _('Most recent snapshots to keep regardless of age.') ],
			[ 'keep_daily',   _('Keep daily'),        _('Days for which to keep the last snapshot of that day.') ],
			[ 'keep_weekly',  _('Keep weekly'),       _('Weeks for which to keep the last snapshot of that week.') ],
			[ 'keep_monthly', _('Keep monthly'),      _('Months for which to keep the last snapshot of that month.') ],
			[ 'keep_yearly',  _('Keep yearly'),       _('Years for which to keep the last snapshot of that year.') ]
		].forEach(function(spec) {
			var opt = s.option(form.Value, spec[0], spec[1], spec[2]);
			opt.datatype = 'uinteger';
			opt.modalonly = true;
			/* 0 is not "keep none": restic treats a zero keep count as unspecified and, on its
			 * own, exits 1 with "no policy was specified" -- turning a backup that succeeded
			 * into a job recorded as failed. Empty already means "do not apply this class"
			 * (and with every field empty, forget is skipped entirely), so a 0 is rejected
			 * here and also treated as empty by restic-job. */
			opt.validate = function(sectionId, value) {
				if (value === '' || value === null || value === undefined)
					return true;
				return (/^[0-9]+$/.test(value) && parseInt(value, 10) > 0)
					? true
					: _('Enter a whole number of 1 or more, or leave empty to skip this class');
			};
		});

		o = s.option(form.DummyValue, '_retention_note', ' ');
		o.modalonly = true;
		o.rawhtml = true;
		o.cfgvalue = function() {
			return '<em>' + _('Leaving every field above empty means no retention policy is applied and <code>forget</code> is skipped entirely. Snapshots then accumulate for ever, which costs storage but never deletes anything unexpectedly.') + '</em>';
		};

		/* ---- integrity check --------------------------------------------------------- */

		s = m.section(form.NamedSection, 'integrity', 'check', _('Integrity check'),
			_('A backup that has never been verified is a hope, not a backup. This runs <code>restic check</code> on its own schedule.'));
		s.addremove = false;

		o = s.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';

		o = s.option(form.Value, 'read_data_subset', _('Verify data'),
			_('Share of the pack files to download and verify, for example <code>5%</code>. This is what detects bit rot at the backend. Leave empty to check only that the index is self-consistent — far cheaper, and far weaker: a structure-only check passes on a repository whose data has silently rotted.'));
		o.placeholder = '5%';

		o = s.option(form.Value, 'schedule', _('Schedule'),
			_('Crontab expression. Weekly is a reasonable default; verifying data costs bandwidth at most backends.'));
		o.placeholder = '10 3 * * 1';

		return m.render();
	},

	/* The schedule is run by this package's own crond, not by the system crontab, so applying
	 * settings has to do two things: rewrite the crontab from the config that was just saved,
	 * and start or stop the daemon when `enabled` changed. `reload` does both -- the init
	 * script's reload_service rewrites the file and then starts or stops accordingly. Calling
	 * sync_cron here instead would leave a freshly enabled schedule with no daemon reading it,
	 * which looks exactly like a backup that never runs.
	 *
	 * This needs `file` exec permission for the init script in the luci-app-restic-control
	 * ACL; without it the call is refused and the user gets the warning below instead. */
	handleSaveApply: function(ev, mode) {
		var self = this;
		return this.super('handleSaveApply', [ ev, mode ]).then(function() {
			return fs.exec('/etc/init.d/restic-backup', [ 'reload' ]).catch(function(e) {
				ui.addNotification(null, E('p', [
					_('Settings were saved, but the scheduler could not be reloaded: '),
					E('code', {}, e.message || String(e)), ' ',
					_('The previous schedule is still in effect. Apply the same change again once that is resolved, or run /etc/init.d/restic-backup reload from the command line.')
				]), 'warning');
			});
		});
	}
});
