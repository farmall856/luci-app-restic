'use strict';
'require view';
'require rpc';
'require ui';

/*
 * Snapshots: the list restic itself reports, not a local record of what we think we sent.
 *
 * This is the page that answers "can I actually restore?", so it deliberately asks the
 * repository rather than reading the state files the Overview uses. A backup job that
 * reports success while the repository holds nothing is exactly the failure this view
 * exists to expose, and a page fed from our own success records could never show it.
 */

var callSnapshots = rpc.declare({ object: 'luci.restic', method: 'snapshots' });

function fmtSize(b) {
	if (b === undefined || b === null) return '-';
	var u = [ 'B', 'KiB', 'MiB', 'GiB', 'TiB' ], i = 0;
	while (b >= 1024 && i < u.length - 1) { b /= 1024; i++; }
	return (i === 0 ? b : b.toFixed(1)) + ' ' + u[i];
}

function fmtTime(iso) {
	if (!iso) return '-';
	var d = new Date(iso);
	return isNaN(d.getTime()) ? iso : d.toLocaleString();
}

return view.extend({
	load: function() {
		return callSnapshots();
	},

	render: function(res) {
		res = res || {};
		var snaps = res.snapshots || [];

		/* An error and an empty list are different answers and are rendered differently.
		 * "0 snapshots" on an unreachable repository would be a lie in the reassuring
		 * direction, which is the worst kind for a backup tool to tell. */
		if (res.error) {
			return E('div', {}, [
				E('h2', {}, _('Snapshots')),
				E('div', { 'class': 'alert-message danger' }, [
					E('strong', {}, _('Could not read the repository.')),
					E('pre', { 'style': 'white-space:pre-wrap;margin-top:0.5em' }, res.error)
				]),
				E('p', {}, _('This is not the same as having no snapshots. Until this is resolved, nothing here can tell you whether a restore is possible.'))
			]);
		}

		if (!snaps.length) {
			return E('div', {}, [
				E('h2', {}, _('Snapshots')),
				E('div', { 'class': 'alert-message warning' },
					_('The repository is reachable and contains no snapshots. If a backup has already reported success, that is a contradiction worth investigating rather than ignoring.'))
			]);
		}

		/* Newest first: the question people open this page with is almost always "when did
		 * it last work", not "when did it first work". */
		snaps.sort(function(a, b) {
			return (new Date(b.time)) - (new Date(a.time));
		});

		var table = E('table', { 'class': 'table cbi-section-table' }, [
			E('tr', { 'class': 'tr table-titles' }, [
				E('th', { 'class': 'th' }, _('Time')),
				E('th', { 'class': 'th' }, _('ID')),
				E('th', { 'class': 'th' }, _('Host')),
				E('th', { 'class': 'th' }, _('Tags')),
				E('th', { 'class': 'th' }, _('Paths')),
				E('th', { 'class': 'th' }, _('Size'))
			])
		]);

		snaps.forEach(function(s) {
			table.appendChild(E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td' }, fmtTime(s.time)),
				E('td', { 'class': 'td' }, E('code', {}, s.short_id || (s.id || '').slice(0, 8))),
				E('td', { 'class': 'td' }, s.hostname || '-'),
				E('td', { 'class': 'td' }, (s.tags || []).join(', ') || '-'),
				E('td', { 'class': 'td', 'style': 'max-width:28em;word-break:break-all' },
					(s.paths || []).join(', ')),
				E('td', { 'class': 'td' },
					fmtSize(s.summary ? s.summary.total_bytes_processed : null))
			]));
		});

		return E('div', {}, [
			E('h2', {}, _('Snapshots')),
			E('p', { 'class': 'cbi-map-descr' },
				_('%d snapshot(s) in the repository. Restores are done from the command line — `restic restore <id> --target /some/path` — deliberately: a restore overwrites files, and a one-click button for it on a router web page is a footgun rather than a feature.').format(snaps.length)),
			table
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
