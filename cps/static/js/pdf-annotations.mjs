/* SVG is served as an inert image. PDF.js keeps its original text and search layers. */
export function overlayMatrix(viewport, base) {
  const [a,b,c,d,e,f] = base;
  const det = a*d-b*c;
  if (!Number.isFinite(det) || Math.abs(det) < 1e-12) throw new Error('Invalid page transform');
  const inverse = [d/det,-b/det,-c/det,a/det,(c*f-d*e)/det,(b*e-a*f)/det];
  const [A,B,C,D,E,F] = viewport;
  const [g,h,i,j,k,l] = inverse;
  return [A*g+C*h,B*g+D*h,A*i+C*j,B*i+D*j,A*k+C*l+E,B*k+D*l+F];
}

async function start(script) {
  const app = globalThis.PDFViewerApplication;
  if (!app) return;
  await app.initializedPromise;
  const root = script.dataset.apiRoot;
  const control = document.createElement('div');
  Object.assign(control.style, {position:'fixed',bottom:'12px',right:'16px',zIndex:'10000',display:'flex',gap:'8px',background:'#222',padding:'8px',borderRadius:'8px',color:'white',font:'13px sans-serif'});
  const toggle = document.createElement('button');
  toggle.textContent = 'Hide handwriting';
  const refresh = document.createElement('button');
  refresh.textContent = 'Refresh handwriting';
  const status = document.createElement('span');
  status.setAttribute('role','status');
  control.append(toggle,refresh,status);
  document.body.append(control);
  let visible = true, metadata = null, revisions = new Map(), generation = 0;
  const documentHashes = new WeakMap();
  toggle.onclick = () => {
    visible = !visible;
    toggle.textContent = visible ? 'Hide handwriting' : 'Show handwriting';
    document.querySelectorAll('.library-handwriting').forEach(layer => { layer.hidden = !visible; });
  };
  async function json(url) {
    const response = await fetch(url, {credentials:'same-origin',cache:'no-store',headers:{Accept:'application/json'}});
    if (!response.ok || !(response.headers.get('content-type') || '').includes('application/json')) throw new Error('Handwriting unavailable');
    return response.json();
  }
  function render(number) {
    if (!metadata) return;
    const page = app.pdfViewer.getPageView(number-1);
    if (!page?.pdfPage || !page.viewport) return;
    page.div.querySelector('.library-handwriting')?.remove();
    const revision = revisions.get(number-1);
    if (!revision) return;
    const geometry = metadata.pages[number-1];
    const base = page.pdfPage.getViewport({scale:1,rotation:0});
    if (Math.abs(base.width-geometry.width)>0.1 || Math.abs(base.height-geometry.height)>0.1) {
      status.textContent = 'Page geometry mismatch'; return;
    }
    const matrix = overlayMatrix(page.viewport.transform,base.transform);
    const image = document.createElement('img');
    image.className = 'library-handwriting';
    image.alt = '';
    image.setAttribute('aria-hidden','true');
    image.draggable = false;
    image.hidden = !visible;
    image.dataset.revision = revision;
    image.src = `${root}/${metadata.file_version}/pages/${number-1}/svg?revision=${revision}`;
    Object.assign(image.style,{position:'absolute',top:'0',left:'0',width:`${geometry.width}px`,height:`${geometry.height}px`,transformOrigin:'0 0',transform:`matrix(${matrix.join(',')})`,pointerEvents:'none',zIndex:'3'});
    page.div.append(image);
  }
  async function reload() {
    const current = ++generation;
    refresh.disabled = true;
    status.textContent = 'Loading…';
    try {
      const next = await json(root);
      const pdf = app.pdfDocument;
      if (!documentHashes.has(pdf)) documentHashes.set(pdf, pdf.getData().then(data => crypto.subtle.digest('SHA-256',data)).then(hash => Array.from(new Uint8Array(hash),byte=>byte.toString(16).padStart(2,'0')).join('')));
      if (await documentHashes.get(pdf) !== next.file_version) {
        document.querySelectorAll('.library-handwriting').forEach(layer => layer.remove());
        metadata = null;
        throw new Error('PDF changed — reload reader');
      }
      const index = await json(`${root}/${next.file_version}/pages`);
      if (current !== generation) return;
      metadata = next;
      revisions = new Map(index.pages.map(item => [item.page,item.revision]));
      document.querySelectorAll('.library-handwriting').forEach(layer => layer.remove());
      for (let number=1; number<=app.pdfViewer.pagesCount; number++) render(number);
      status.textContent = revisions.size ? `${revisions.size} annotated pages` : 'No handwriting';
    } catch (error) { status.textContent = 'Handwriting unavailable — retry refresh'; }
    finally { if (current===generation) refresh.disabled = false; }
  }
  refresh.onclick = reload;
  app.eventBus.on('pagerendered', ({pageNumber}) => render(pageNumber));
  app.eventBus.on('pagesinit', reload);
  app.eventBus.on('rotationchanging', () => { for (let n=1;n<=app.pdfViewer.pagesCount;n++) render(n); });
  window.addEventListener('focus',reload);
  if (app.pdfDocument) await reload();
}

if (typeof document !== 'undefined') {
  const script = document.querySelector('script[data-annotation-reader]');
  const ready = () => start(script).catch(() => {});
  if (globalThis.PDFViewerApplication) ready();
  else window.addEventListener('webviewerloaded',ready,{once:true});
}
