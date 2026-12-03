/* Account favorites. Text content is always inserted as text, never HTML. */
(function () {
    "use strict";
    function errorText(error) { return error.message || "收藏操作失败，请重试。"; }
    async function api(url, value) {
        const options = {headers: {Accept: "application/json", "X-Library-Domain": document.querySelector('meta[name="library-domain"]')?.content || "books"}, cache: "no-store"};
        if (value !== undefined) {
            options.method = "PUT";
            options.headers["Content-Type"] = "application/json";
            options.headers["X-CSRFToken"] = document.querySelector('[name="csrf_token"]').value;
            options.body = JSON.stringify({favorite: value});
        }
        const response = await fetch(url, options);
        if (response.status === 401 || response.redirected) throw new Error("登录已失效，请重新登录。");
        if (!response.ok) throw new Error("收藏操作失败，请重试。");
        return response.json();
    }
    document.querySelectorAll("[data-favorite-url]").forEach(async function (button) {
        if (button.dataset.favoriteInitialized) return;
        button.dataset.favoriteInitialized = "true";
        const error = button.parentElement.querySelector("[data-favorite-error]");
        let favorite;
        function display(value) {
            favorite = value;
            button.textContent = value ? "♥ 已收藏 · 取消收藏" : "♡ 收藏书籍";
            button.setAttribute("aria-pressed", String(value));
        }
        async function read() { display((await api(button.dataset.favoriteUrl)).favorite); }
        button.addEventListener("click", async function () {
            button.disabled = true;
            error.textContent = "";
            try {
                if (favorite === undefined) await read();
                else display((await api(button.dataset.favoriteUrl, !favorite)).favorite);
            } catch (e) { error.textContent = errorText(e); }
            finally { button.disabled = false; }
        });
        try { await read(); }
        catch (e) { button.textContent = "重试加载收藏状态"; error.textContent = errorText(e); }
        finally { button.disabled = false; }
    });
    const list = document.getElementById("favorite-list");
    if (!list || list.dataset.favoriteInitialized) return;
    list.dataset.favoriteInitialized = "true";
    const cards = document.getElementById("favorite-books");
    const status = document.getElementById("favorite-status");
    const more = document.getElementById("favorite-more");
    const retry = document.getElementById("favorite-retry");
    const query = document.getElementById("favorite-query");
    let offset = 0, search = "", busy = false;
    async function load(reset) {
        if (busy) return;
        if (reset) { offset = 0; search = query.value; cards.replaceChildren(); }
        busy = true; more.disabled = true; retry.hidden = true; status.textContent = "正在加载…";
        try {
            const url = new URL(list.dataset.url, location.href);
            url.search = new URLSearchParams({offset, limit: 30, search}).toString();
            const page = await api(url);
            page.rows.forEach(function (book) {
                const card = document.createElement("div"); card.className = "col-sm-3 col-lg-2 col-xs-6 book";card.dataset.managedBookId=book.id;card.dataset.managedBookUuid=book.uuid;card.dataset.managedBookTitle=book.title;
                const link = document.createElement("a"); link.href = list.dataset.bookBase.replace(/0$/, book.id);
                const cover = document.createElement("img"); cover.src = list.dataset.coverBase.replace(/0$/, book.id); cover.alt = "";
                cover.style.cssText = "max-width:100%;height:180px;object-fit:contain;margin-top:20px";
                const title = document.createElement("h3"); title.textContent = book.title;
                const author = document.createElement("p"); author.textContent = book.authors;
                link.append(cover, title); card.append(link, author); cards.append(card);
            });
            offset += page.rows.length;
            status.textContent = page.total ? "共 " + page.total + " 本收藏" : (search ? "没有匹配的收藏" : "还没有收藏，打开书籍详情即可收藏。");
            more.hidden = offset >= page.total;
        } catch (e) { status.textContent = errorText(e); retry.hidden = false; }
        finally { busy = false; more.disabled = false; }
    }
    document.getElementById("favorite-search").addEventListener("submit", function (e) { e.preventDefault(); load(true); });
    more.addEventListener("click", function () { load(false); });
    retry.addEventListener("click", function () { load(false); });
    load(true);
    window.addEventListener('bookmanagementchange',()=>load(true));
}());
