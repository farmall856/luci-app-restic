'use strict';
'require view';
'require rpc';
'require poll';
'require ui';
'require uci';

/*
 * Overview: what the repository is doing right now, and the controls to change that.
 *
 * Every number on this page comes from the JSON state files that /usr/sbin/restic-job
 * writes, NOT from a live restic call. That is deliberate. The state files are written by
 * cron runs and UI runs alike, so this page reports on what actually happened rather than
 * on a code path only the UI takes -- and it still renders correctly when the repository
 * backend is unreachable, which is precisely when someone opens it.
 */

var callStatus = rpc.declare({ object: 'luci.restic', method: 'status' });
var callLog    = rpc.declare({ object: 'luci.restic', method: 'log',
                               params: [ 'job', 'lines' ] });
var callRun    = rpc.declare({ object: 'luci.restic', method: 'run',    params: [ 'job' ] });
var callCheck  = rpc.declare({ object: 'luci.restic', method: 'check' });
var callInit   = rpc.declare({ object: 'luci.restic', method: 'init' });
var callUnlock = rpc.declare({ object: 'luci.restic', method: 'unlock' });

function fmtTime(epoch) {
	if (!epoch) return '-';
	var d = new Date(epoch * 1000);
	return d.toLocaleString();
}

function fmtDuration(from, to) {
	if (!from || !to || to < from) return '-';
	var s = to - from;
	if (s < 60) return s + 's';
	if (s < 3600) return Math.floor(s / 60) + 'm ' + (s % 60) + 's';
	return Math.floor(s / 3600) + 'h ' + Math.floor((s % 3600) / 60) + 'm';
}

/* A job that has never run is not a failure, and must not be coloured as one. "never run"
 * and "failed" send a reader to completely different places, so they get different words
 * and different colours -- the same distinction the status method preserves between
 * "no snapshots" and "cannot reach the repository". */
function statusBadge(st) {
	var map = {
		ok:      [ _('OK'),      '#4caf50' ],
		fail:    [ _('FAILED'),  '#f44336' ],
		running: [ _('running'), '#2196f3' ]
	};
	var e = map[st] || [ _('never run'), '#9e9e9e' ];
	return E('span', {
		'style': 'background:' + e[1] + ';color:#fff;padding:2px 8px;' +
		         'border-radius:3px;font-weight:bold;white-space:nowrap'
	}, e[0]);
}

function showLog(job) {
	callLog(job, 400).then(function(res) {
		var text = (res && res.lines) ? res.lines
		         : (res && res.error) ? res.error
		         : _('No log output yet.');
		ui.showModal(_('Log: %s').format(job), [
			E('pre', {
				'style': 'max-height:60vh;overflow:auto;white-space:pre-wrap;' +
				         'font-size:90%;background:#1e1e1e;color:#ddd;padding:1em'
			}, text),
			E('div', { 'class': 'right' }, [
				E('button', {
					'class': 'btn cbi-button',
					'click': ui.hideModal
				}, _('Close'))
			])
		]);
	});
}

/* Start-buttons are disabled while a run is in flight and re-enabled by the next poll.
 * Without that, an impatient double-click starts a second restic against the same
 * repository, the second one blocks on the first one's lock, and the user is left with a
 * job that looks hung. */
function actionButton(label, cls, busy, fn) {
	return E('button', {
		'class': 'btn ' + cls,
		'disabled': busy ? 'disabled' : null,
		'click': ui.createHandlerFn(this, fn)
	}, label);
}

return view.extend({
	load: function() {
		return Promise.all([ callStatus(), uci.load('restic') ]);
	},

	render: function(data) {
		var self = this;
		var st = data[0] || {};

		var container = E('div', { 'id': 'restic-overview' });

		function draw(st) {
			var jobs = st.jobs || [];
			var byName = {};
			jobs.forEach(function(j) { byName[j.job] = j; });

			var anyRunning = jobs.some(function(j) { return j.status === 'running'; });

			var rows = [];

			/* Configuration banner. A freshly installed package is unconfigured, which is
			 * a normal state and not an error -- so it gets an instruction, not a warning
			 * the user cannot act on. */
			if (!st.configured) {
				rows.push(E('div', { 'class': 'alert-message warning' }, [
					E('strong', {}, _('Not configured yet.')), ' ',
					st.reason ? st.reason + '. ' : '',
					_('Set the repository under Settings, and place the repository password in the file named there (0600, root-owned, one line).')
				]));
			} else if (!st.enabled) {
				rows.push(E('div', { 'class': 'alert-message warning' },
					_('Configured, but disabled. No backup will run on a schedule until you enable it under Settings.')));
			}

			/* Per-job cards, one for each configured backup job plus the integrity check.
			 * Sections are read from UCI rather than from the state files, so a job that
			 * has never run still appears -- a job silently missing from this page is the
			 * failure mode that makes a backup page worse than no page. */
			var sections = [];
			uci.sections('restic', 'job', function(s) {
				sections.push({ name: s['.name'], kind: 'backup',
				                schedule: s.schedule, enabled: s.enabled !== '0' });
			});
			var chk = uci.get('restic', 'integrity');
			if (chk)
				sections.push({ name: 'check', kind: 'check',
				                schedule: chk.schedule, enabled: chk.enabled !== '0' });

			var table = E('table', { 'class': 'table cbi-section-table' }, [
				E('tr', { 'class': 'tr table-titles' }, [
					E('th', { 'class': 'th' }, _('Job')),
					E('th', { 'class': 'th' }, _('Status')),
					E('th', { 'class': 'th' }, _('Last run')),
					E('th', { 'class': 'th' }, _('Took')),
					E('th', { 'class': 'th' }, _('Detail')),
					E('th', { 'class': 'th' }, _('Schedule')),
					E('th', { 'class': 'th right' }, _('Actions'))
				])
			]);

			sections.forEach(function(sec) {
				var j = byName[sec.name] || {};
				var busy = anyRunning;
				var run = (sec.kind === 'backup')
					? function() { return callRun(sec.name).then(function() {
							ui.addNotification(null, E('p', _('Backup started.')), 'info');
						}); }
					: function() { return callCheck().then(function() {
							ui.addNotification(null, E('p', _('Integrity check started.')), 'info');
						}); };

				table.appendChild(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td' }, [
						E('strong', {}, sec.name),
						sec.enabled ? '' : E('div', { 'style': 'color:#888' }, _('(disabled)'))
					]),
					E('td', { 'class': 'td' }, statusBadge(j.status)),
					E('td', { 'class': 'td' }, fmtTime(j.finished || j.started)),
					E('td', { 'class': 'td' }, fmtDuration(j.started, j.finished)),
					E('td', { 'class': 'td', 'style': 'max-width:24em' }, j.message || '-'),
					E('td', { 'class': 'td' },
						E('code', {}, sec.schedule || _('not scheduled'))),
					E('td', { 'class': 'td right', 'style': 'white-space:nowrap' }, [
						E('button', {
							'class': 'btn cbi-button-action',
							'disabled': busy ? 'disabled' : null,
							'click': ui.createHandlerFn(self, run)
						}, _('Run now')),
						' ',
						E('button', {
							'class': 'btn cbi-button-neutral',
							'click': ui.createHandlerFn(self, function() { showLog(sec.name); })
						}, _('Log'))
					])
				]));
			});

			rows.push(table);

			/* Unlock is separated from the job actions and described rather than merely
			 * labelled. It is the one control here that can do harm: a lock may be held by
			 * a run that is still alive, and removing it lets a second restic write to the
			 * same repository. */
			rows.push(E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Repository maintenance')),
				E('p', {}, _('restic locks the repository while it runs. A lock left behind by a killed or crashed run blocks every later job with "repository is already locked". Remove it only once you are sure no backup is still running -- clearing a live lock lets two runs write to the same repository at once.')),
				E('button', {
					'class': 'btn cbi-button-negative',
					'disabled': anyRunning ? 'disabled' : null,
					'click': ui.createHandlerFn(self, function() {
						return callUnlock().then(function() {
							ui.addNotification(null, E('p', _('Unlock requested.')), 'info');
						});
					})
				}, _('Remove stale locks')),

				/* Creating the repository is a separate, explicit action and the only one that
				 * writes to a path restic could not open. A backup or check run deliberately
				 * never does this: "repository does not exist" is also what an unmounted disk
				 * or an unreachable share looks like, so a run that initialised one would
				 * report a successful backup of nothing at all. */
				E('h3', { 'style': 'margin-top:1.5em' }, _('Create the repository')),
				E('p', {}, _('Run this once, after checking that the repository path is the disk or bucket you mean. A backup or check never creates a repository on its own, because "no repository here" is also what an unmounted disk looks like -- initialising there would report a successful backup of nothing. On a repository that already exists this changes nothing.')),
				E('button', {
					'class': 'btn cbi-button-action',
					'disabled': anyRunning ? 'disabled' : null,
					'click': ui.createHandlerFn(self, function() {
						ui.showModal(_('Create the repository?'), [
							E('p', {}, _('This writes a new restic repository at the configured repository path, if there is not one there already. It does not delete anything.')),
							E('div', { 'class': 'right' }, [
								E('button', {
									'class': 'btn',
									'click': ui.hideModal
								}, _('Cancel')),
								' ',
								E('button', {
									'class': 'btn cbi-button-action important',
									'click': ui.createHandlerFn(self, function() {
										ui.hideModal();
										return callInit().then(function() {
											ui.addNotification(null, E('p', _('Repository initialisation started.')), 'info');
										});
									})
								}, _('Initialise'))
							])
						]);
					})
				}, _('Initialise repository'))
			]));

			/* The feed is not added to the system repository list (owut would send it to the
			 * ASU server, which rejects custom repositories) and the signing key is only in the
			 * private keys dir. The helper refreshes the official key copies before updating,
			 * so the user runs one command without remembering --repository/--keys-dir. */
			rows.push(E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Updating this package')),
				E('p', {}, _('To refresh the key copies and update luci-app-restic and restic from the signed feed without trusting the signing key globally, run this on the router:')),
				E('pre', {
					'style': 'white-space:pre-wrap;overflow-wrap:anywhere;background:#1e1e1e;color:#ddd;padding:1em'
				}, 'luci-app-restic-feed update')
			]));

			/* This package's version comes from the installed package (the rpcd backend reads
			 * it with apk at run time), then restic's own version:
			 * "luci-app-restic 1.3.3 · restic 0.17.3 compiled with ...". Either part is left
			 * out when it is unknown. */
			var versions = [];
			if (st.package_version)
				versions.push('luci-app-restic ' + st.package_version);
			if (st.version)
				versions.push(st.version);
			rows.push(E('div', { 'style': 'color:#888;margin-top:1em' },
				versions.join(' · ')));

			return rows;
		}

		function repaint(st) {
			while (container.firstChild) container.removeChild(container.firstChild);
			draw(st).forEach(function(n) { container.appendChild(n); });
		}

		repaint(st);

		/* Two seconds while something is running, ten when idle. A backup writes its state
		 * file only at start and finish, so a faster poll buys nothing except load on a
		 * router that is currently busy doing the backup. */
		poll.add(function() {
			return callStatus().then(function(newSt) { repaint(newSt || {}); });
		}, 5);

		return E('div', {}, [
			E('h2', {}, _('Restic Backup')),
			E('p', { 'class': 'cbi-map-descr' },
				_('Deduplicating, encrypted, snapshot-based backups. Every snapshot is a full restorable image and only changed data is uploaded, so an old snapshot cannot be corrupted by a later run -- which is the difference between this and a file sync.')),
			container
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
