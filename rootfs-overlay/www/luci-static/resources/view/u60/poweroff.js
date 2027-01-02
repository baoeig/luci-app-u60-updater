'use strict';
'require view';
'require rpc';
'require ui';

var callStatus = rpc.declare({
	object: 'u60-updater',
	method: 'status',
	expect: { '': {} }
});

var callPoweroff = rpc.declare({
	object: 'u60-updater',
	method: 'poweroff',
	expect: { '': {} }
});

return view.extend({
	handlePoweroff: function() {
		var self = this;

		ui.showModal('确认关机', [
			E('p', '即将安全关闭 U60 Pro。关机过程会保存电池电量并刷新电量计状态。'),
			E('p', '若已连接 USB 充电线，设备会进入静默关机充电；如需再次使用，请长按机身电源键开机。'),
			E('p', { 'class': 'alert-message warning' },
				'关机期间请勿进行固件升级。确认后网页连接即将断开。'),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, '取消'),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-negative important',
					'click': ui.createHandlerFn(self, function() {
						return callPoweroff().then(function(res) {
							ui.hideModal();
							if (res && res.ok) {
								self.btnPoweroff.disabled = true;
								self.fldStatus.textContent = res.message ||
									'正在安全关机，页面连接即将断开…';
								ui.showModal('正在关机', [
									E('p', { 'class': 'spinning' },
										'正在安全关机，页面连接即将断开…')
								]);
							}
							else {
								ui.addNotification(null,
									E('p', '关机失败：' + ((res && res.error) || '未知错误')),
									'error');
							}
						}).catch(function(err) {
							ui.hideModal();
							ui.addNotification(null, E('p', '关机失败：' + err), 'error');
						});
					})
				}, '确认关机')
			])
		]);
	},

	load: function() {
		return callStatus().catch(function() { return {}; });
	},

	render: function(st) {
		st = st || {};
		var upgrading = !!(st.upgrade && st.upgrade.running);

		this.fldStatus = E('p', { 'id': 'u60-poweroff-status' },
			upgrading ? '固件升级正在进行，完成前禁止关机。' : '');

		this.btnPoweroff = E('button', {
			'class': 'cbi-button cbi-button-negative important',
			'click': ui.createHandlerFn(this, 'handlePoweroff'),
			'disabled': upgrading
		}, '立即关机');

		return E('div', {}, [
			E('h2', {}, '关机'),
			E('div', { 'class': 'cbi-map-descr' },
				'安全关闭 ZTE U60 Pro (MU5250)。点击关机后，系统会保存电池电量并刷新电量计状态，然后切断供电。' +
				'若此时已插入 USB 充电线，设备会进入静默关机充电模式；关机后请长按机身电源键重新开机。'),
			E('div', { 'class': 'cbi-section' }, [
				E('p', '关机前请确认没有正在进行的固件升级，以免写入过程中断电损坏系统。'),
				this.fldStatus,
				E('hr'),
				this.btnPoweroff
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
