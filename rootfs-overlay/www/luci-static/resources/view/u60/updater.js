'use strict';
'require view';
'require form';
'require rpc';
'require ui';
'require poll';

var callStatus = rpc.declare({
	object: 'u60-updater',
	method: 'status',
	expect: { '': {} }
});

var callLog = rpc.declare({
	object: 'u60-updater',
	method: 'log',
	expect: { '': {} }
});

var callCheck = rpc.declare({
	object: 'u60-updater',
	method: 'check',
	expect: { '': {} }
});

var callUpgrade = rpc.declare({
	object: 'u60-updater',
	method: 'upgrade',
	params: [ 'tag' ],
	expect: { '': {} }
});

var callRollback = rpc.declare({
	object: 'u60-updater',
	method: 'rollback',
	params: [ 'confirm' ],
	expect: { '': {} }
});

var UPGRADE_RESULT_TEXT = {
	running: '升级进行中…',
	success: '升级成功',
	failed: '升级失败',
	skipped: '版本相同，未执行'
};

function orDash(v) {
	return (v === undefined || v === null || v === '') ? '-' : String(v);
}

return view.extend({
	lastStatus: null,
	logVisible: false,

	load: function() {
		return callStatus().catch(function() { return {}; });
	},

	refresh: function() {
		var self = this;
		return callStatus().then(function(st) {
			self.updateStatus(st);
			if ((st && st.upgrade && st.upgrade.running) || self.logVisible)
				return callLog().then(function(lr) { self.updateLog(lr); });
		}).catch(function() {});
	},

	updateStatus: function(st) {
		st = st || {};
		this.lastStatus = st;

		var v = st.version || {};
		var b = st.bootctl || {};
		var c = st.check || {};
		var u = st.upgrade || {};

		var vs = orDash(v.release_tag);
		if (v.upstream_short)
			vs += '（提交 ' + v.upstream_short + '）';
		if (v.build_time)
			vs += '，构建于 ' + v.build_time;
		this.fldVersion.textContent = vs;

		this.fldSlot.textContent = orDash(b.current_rootfs);
		this.fldPrev.textContent = orDash(b.previous_rootfs);
		this.fldBoot.textContent = orDash(b.boot_mode) +
			'（启动失败计数 ' + orDash(b.boot_fail_count) +
			'，上次启动 ' + orDash(b.last_boot_status) + '）';

		if (c.time) {
			if (c.error)
				this.fldCheck.textContent = c.time + '，失败：' + c.error;
			else
				this.fldCheck.textContent = c.time + '，最新版本 ' + orDash(c.tag) +
					(c.update_available ? '（可升级）' : '（已是最新）');
		}
		else {
			this.fldCheck.textContent = '尚未检查';
		}

		if (u.running)
			this.fldUpgrade.textContent = '升级进行中…';
		else if (u.result)
			this.fldUpgrade.textContent = (UPGRADE_RESULT_TEXT[u.result] || u.result) +
				(u.tag ? '（' + u.tag + '）' : '') + (u.time ? '，' + u.time : '');
		else
			this.fldUpgrade.textContent = '无记录';

		if (c.tag && !c.error) {
			this.relTag.textContent = c.tag + (c.update_available ? '（新版本）' : '（与当前版本相同）');
			this.relPub.textContent = orDash(c.published);
			this.relNotes.textContent = c.notes || '（无发布说明）';
			this.relBox.style.display = '';
		}

		this.btnUpgrade.disabled = !!u.running || !(c.tag && !c.error && c.update_available);

		var prevReady = (b.previous_rootfs || '').indexOf('(ready)') > -1;
		this.btnRollback.disabled = !!u.running || !prevReady;

		if (u.running)
			this.logVisible = true;
		this.logBox.style.display = this.logVisible ? '' : 'none';
	},

	updateLog: function(lr) {
		lr = lr || {};
		if (typeof lr.log === 'string' && this.logPre) {
			this.logPre.textContent = lr.log || '（暂无日志）';
			this.logPre.scrollTop = this.logPre.scrollHeight;
		}
	},

	handleCheck: function() {
		var self = this;
		ui.showModal('检查更新', [
			E('p', { 'class': 'spinning' }, '正在从 GitHub 获取最新 Release 信息…')
		]);
		return callCheck().then(function(res) {
			ui.hideModal();
			if (!res || res.ok === false) {
				var msg = (res && res.check && res.check.error) || '未知错误';
				ui.addNotification(null, E('p', '检查更新失败：' + msg), 'error');
			}
			return self.refresh();
		}).catch(function(err) {
			ui.hideModal();
			ui.addNotification(null, E('p', '检查更新失败：' + err), 'error');
		});
	},

	handleUpgrade: function() {
		var self = this;
		var st = this.lastStatus || {};
		var c = st.check || {};
		var v = st.version || {};

		if (!c.tag || !c.update_available)
			return;

		ui.showModal('确认升级', [
			E('p', [
				'即将把固件从 ', E('strong', {}, orDash(v.release_tag)),
				' 升级到 ', E('strong', {}, c.tag), '。'
			]),
			E('p', '升级会下载完整固件包并写入备用槽位，完成后设备自动重启，期间请勿断电。' +
				'新版本首次启动受 90 秒健康看门狗保护，异常时会自动回退到当前版本。'),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, '取消'),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-positive important',
					'click': ui.createHandlerFn(self, function() {
						return callUpgrade(c.tag).then(function(res) {
							ui.hideModal();
							if (res && res.ok) {
								self.logVisible = true;
								ui.addNotification(null,
									E('p', '升级任务已在后台启动，可在下方查看实时日志。'), 'info');
							}
							else {
								ui.addNotification(null,
									E('p', '启动升级失败：' + ((res && res.error) || '未知错误')), 'error');
							}
							return self.refresh();
						}).catch(function(err) {
							ui.hideModal();
							ui.addNotification(null, E('p', '启动升级失败：' + err), 'error');
						});
					})
				}, '开始升级')
			])
		]);
	},

	handleRollback: function() {
		var self = this;
		var st = this.lastStatus || {};
		var b = st.bootctl || {};

		ui.showModal('确认回退', [
			E('p', [ '即将执行 ', E('code', {}, 'u60-bootctl rollback'), '，切换回上一版系统槽位：' ]),
			E('p', {}, E('code', {}, orDash(b.previous_rootfs))),
			E('p', '确认后设备会立即重启进入上一版固件，当前版本将保留为新的回退槽位。'),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, '取消'),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-negative important',
					'click': ui.createHandlerFn(self, function() {
						return callRollback('yes').then(function(res) {
							ui.hideModal();
							if (res && res.ok)
								ui.addNotification(null,
									E('p', '已切换回退槽位，设备即将重启：' + (res.output || '')), 'info');
							else
								ui.addNotification(null,
									E('p', '回退失败：' + ((res && (res.error || res.output)) || '未知错误')), 'error');
							return self.refresh();
						}).catch(function(err) {
							ui.hideModal();
							ui.addNotification(null, E('p', '回退失败：' + err), 'error');
						});
					})
				}, '确认回退并重启')
			])
		]);
	},

	render: function(st) {
		var self = this;

		this.fldVersion = E('td', { 'class': 'td left' }, '-');
		this.fldSlot = E('td', { 'class': 'td left' }, '-');
		this.fldPrev = E('td', { 'class': 'td left' }, '-');
		this.fldBoot = E('td', { 'class': 'td left' }, '-');
		this.fldCheck = E('td', { 'class': 'td left' }, '-');
		this.fldUpgrade = E('td', { 'class': 'td left' }, '-');

		function row(label, td) {
			return E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td left', 'width': '25%' }, label),
				td
			]);
		}

		var statusSection = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, '运行状态'),
			E('table', { 'class': 'table' }, [
				row('当前固件版本', this.fldVersion),
				row('当前系统槽位', this.fldSlot),
				row('回退槽位', this.fldPrev),
				row('启动模式', this.fldBoot),
				row('最近检查', this.fldCheck),
				row('最近升级', this.fldUpgrade)
			])
		]);

		this.btnCheck = E('button', {
			'class': 'cbi-button cbi-button-action',
			'click': ui.createHandlerFn(this, 'handleCheck')
		}, '检查更新');

		this.btnUpgrade = E('button', {
			'class': 'cbi-button cbi-button-positive',
			'click': ui.createHandlerFn(this, 'handleUpgrade'),
			'disabled': true
		}, '立即升级');

		this.btnRollback = E('button', {
			'class': 'cbi-button cbi-button-negative',
			'click': ui.createHandlerFn(this, 'handleRollback'),
			'disabled': true
		}, '回退上一版');

		this.relTag = E('span', {}, '-');
		this.relPub = E('span', {}, '-');
		this.relNotes = E('pre', {
			'style': 'white-space:pre-wrap; max-height:16em; overflow:auto; border:1px solid #ccc; padding:.5em'
		}, '');
		this.relBox = E('div', { 'style': 'display:none; margin-top:1em' }, [
			E('h4', {}, '最新 Release'),
			E('p', {}, [ '版本号：', this.relTag ]),
			E('p', {}, [ '发布时间：', this.relPub ]),
			this.relNotes
		]);

		this.logPre = E('pre', {
			'style': 'white-space:pre-wrap; max-height:24em; overflow:auto; border:1px solid #ccc; padding:.5em'
		}, '');
		this.logBox = E('div', { 'style': 'display:none; margin-top:1em' }, [
			E('h4', {}, '升级日志'),
			this.logPre
		]);

		var actionSection = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, '在线升级与回退'),
			E('div', {}, [ this.btnCheck, ' ', this.btnUpgrade, ' ', this.btnRollback ]),
			this.relBox,
			this.logBox
		]);

		var m = new form.Map('u60_updater');
		var s = m.section(form.NamedSection, 'main', 'updater', '升级设置',
			'保存并应用后，定时计划会自动同步到系统计划任务（/etc/crontabs/root）。');
		var o;

		o = s.option(form.Value, 'github_repo', 'GitHub 仓库',
			'固件发布仓库，格式 owner/repo');
		o.placeholder = 'baoeig/openwrt-Mu5250';

		o = s.option(form.Value, 'mirror', 'GitHub 加速镜像前缀',
			'可选。例如 https://gh-proxy.com/，留空为直连 GitHub；直连失败时检查更新也会自动尝试该镜像');
		o.placeholder = 'https://gh-proxy.com/';

		o = s.option(form.Flag, 'auto_update', '启用定时自动升级',
			'按计划自动检查最新 Release，仅当版本号与当前版本不同才执行升级（升级完成后设备会自动重启）');
		o.rmempty = false;

		o = s.option(form.ListValue, 'schedule_type', '计划方式');
		o.value('daily', '每天定时');
		o.value('cron', '自定义 Cron 表达式');
		o.default = 'daily';
		o.depends('auto_update', '1');

		o = s.option(form.Value, 'hour', '小时 (0-23)');
		o.datatype = 'range(0,23)';
		o.default = '4';
		o.depends({ auto_update: '1', schedule_type: 'daily' });

		o = s.option(form.Value, 'minute', '分钟 (0-59)');
		o.datatype = 'range(0,59)';
		o.default = '0';
		o.depends({ auto_update: '1', schedule_type: 'daily' });

		o = s.option(form.Value, 'cron_expr', 'Cron 表达式',
			'标准 5 字段，例如 0 4 * * * 表示每天 04:00');
		o.depends({ auto_update: '1', schedule_type: 'cron' });

		return m.render().then(function(mapEl) {
			var root = E('div', {}, [
				E('h2', {}, 'U60 固件升级'),
				E('div', { 'class': 'cbi-map-descr' },
					'ZTE U60 Pro (MU5250) OpenWrt 固件在线升级：检查 GitHub Release、一键升级到 A/B 备用槽位、异常自动回退。'),
				statusSection,
				actionSection,
				mapEl
			]);

			self.updateStatus(st);
			poll.add(L.bind(self.refresh, self), 5);

			return root;
		});
	}
});
