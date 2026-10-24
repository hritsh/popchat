import Foundation

/// CSS/JS that turns chatgpt.com into a bare answer view inside Quick Chat.
/// ChatGPT's class names are hashed, so this keys off stable ids/landmarks and tags the composer at runtime.
enum QuickStyle {
    static let css = """
    #app-shell-sidebar, aside.app-shell-left-panel, header.shell-header-controls, #page-header,
    [data-testid="sidebar"], nav[aria-label="Chat history"] { display: none !important; }
    [data-popchat-composer] { position: fixed !important; left: -10000px !important; top: 0 !important;
      width: 720px !important; opacity: 0 !important; pointer-events: none !important; }
    html, body { overscroll-behavior: none; }
    ::-webkit-scrollbar { width: 6px; } ::-webkit-scrollbar-thumb { background: rgba(255,255,255,.14); border-radius: 3px; }
    """

    static let script = """
    (() => {
      if (window.__popchatQuick) return;
      window.__popchatQuick = true;
      const style = document.createElement('style');
      style.id = 'popchat-quick-style';
      style.textContent = `\(css)`;
      document.documentElement.appendChild(style);
      let queued = false;
      const tag = () => {
        queued = false;
        if (!window.__popchatQuick) return;
        if (!style.isConnected) document.documentElement.appendChild(style);
        const ed = document.querySelector('.ProseMirror, #prompt-textarea');
        const fs = ed && (ed.closest('fieldset') || ed.closest('form'));
        const root = fs && fs.parentElement;
        if (root && !root.hasAttribute('data-popchat-composer')) root.setAttribute('data-popchat-composer', '');
      };
      window.__popchatObserver = new MutationObserver(() => { if (!queued) { queued = true; requestAnimationFrame(tag); } });
      window.__popchatObserver.observe(document.documentElement, { childList: true, subtree: true });
      tag();
    })();
    """

    static let removeScript = """
    (() => {
      window.__popchatQuick = false;
      if (window.__popchatObserver) window.__popchatObserver.disconnect();
      const s = document.getElementById('popchat-quick-style'); if (s) s.remove();
      document.querySelectorAll('[data-popchat-composer]').forEach(e => e.removeAttribute('data-popchat-composer'));
    })();
    """
}
