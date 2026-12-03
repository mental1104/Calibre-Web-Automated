/** 跟踪详情页和各格式阅读器的离开与恢复；进入时间由服务端记录，与进度保存无关。 */
(function () {
  'use strict';
  const script = document.querySelector('[data-book-access]');
  let sent = false;

  /** 提交 node 所属书籍访问；无返回值，Beacon 入队失败时使用可跨卸载存活的请求。
   * @param {HTMLElement} node 保存账号、书籍 UUID、令牌与提交地址的页面标记。
   */
  function touch(node = script) {
    const body = new FormData();
    body.set('csrf_token', node.dataset.csrf);
    body.set('owner', node.dataset.owner);
    body.set('uuid', node.dataset.uuid);
    if (!navigator.sendBeacon || !navigator.sendBeacon(node.dataset.url, body)) {
      void fetch(node.dataset.url, {method: 'POST', body, credentials: 'same-origin', keepalive: true}).catch(() => {});
    }
  }

  /** 同一轮隐藏只发送一次，避免 visibilitychange 与 pagehide 重复写入。 */
  function leave() {
    const active = script || document.querySelector('[data-book-access]');
    if (sent || !active) return;
    sent = true;
    touch(active);
  }

  /** 标签恢复后允许再次记录退出；恢复缓存页面时补记进入时间。 */
  function resume() {
    const active = script || document.querySelector('[data-book-access]');
    if (sent && active) touch(active);
    sent = false;
  }
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) leave();
    else resume();
  });
  window.addEventListener('pagehide', leave);
  window.addEventListener('pageshow', resume);
  // 旧书库在弹窗中展示详情；关闭弹窗也代表一次离开。
  window.addEventListener('bookaccessleave', event => {if (event.detail) touch(event.detail);});
}());
