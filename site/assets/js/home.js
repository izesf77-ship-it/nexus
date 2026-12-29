(() => {
  "use strict";
  const one = (selector, root = document) => root.querySelector(selector);
  const all = (selector, root = document) => Array.from(root.querySelectorAll(selector));
  const html = document.documentElement;
  const theme = one(".theme");
  const mast = one(".mast");
  const menu = one(".menu");
  const nav = one("#nav");
  function paint() {
    const dark = html.dataset.theme === "dark";
    theme.setAttribute("aria-pressed", String(dark));
    one('meta[name="theme-color"]').content = dark ? "#0b0d14" : "#ffffff";
  }
  theme.onclick = () => {
    html.dataset.theme = html.dataset.theme === "dark" ? "light" : "dark";
    try { localStorage.setItem("nexus-site-theme", html.dataset.theme); } catch {}
    paint();
    updateShot();
  };
  paint();
  function menuOpen(open) {
    menu.setAttribute("aria-expanded", String(open));
    nav.classList.toggle("open", open);
    menu.setAttribute("aria-label", open ? "Закрыть меню" : "Меню");
  }
  menu.onclick = () => menuOpen(!nav.classList.contains("open"));
  document.addEventListener("click", e => {
    if (!menu.contains(e.target)) menuOpen(false);
  });
  document.addEventListener("focusin", e => {
    if (!mast.contains(e.target)) menuOpen(false);
  });
  document.addEventListener("keydown", e => {
    if (e.key === "Escape" && nav.classList.contains("open")) {
      menuOpen(false);
      menu.focus();
    }
  });
  matchMedia("(min-width:901px)").addEventListener("change", () => menuOpen(false));
  const scroll = () => mast.classList.toggle("scrolled", window.scrollY > 0);
  window.addEventListener("scroll", scroll, {passive:true});
  scroll();

  // All scenes are local illustrations. No account, contact or microphone access.
  const hero = one(".hero");
  const dots = all("[data-go]");
  const floats = [["wave","heart"],["bubble","stars"],["laugh","fire"]];
  const emoji = name => "assets/emoji/" + name + ".png";
  for (const height of [2,3,1,3,5,4,2,1,2,3,4,2,1,3,4,5,3,2,1,2,4,3,2,1,2,5,3,4,1,2,3,4,2,1,2,1]) {
    const bar = document.createElement("i");
    bar.style.height = height * 19 + "%";
    one(".waveform").append(bar);
  }
  for (const name of ["smile","fire","laugh","heart","cool","wave","dog","peak","stars","party","rocket","love","bubble","lock","hug"]) {
    const img = new Image();
    img.alt = "";
    img.loading = "lazy";
    img.src = emoji(name);
    one(".emoji-grid").append(img);
  }
  function showScene(index) {
    const scene = (index + dots.length) % dots.length;
    hero.dataset.scene = scene;
    dots.forEach((dot,i) => dot.setAttribute("aria-pressed", String(i === scene)));
    all(".captions > div").forEach((caption,i) => caption.hidden = i !== scene);
    [".chat",".calling",".stickers"].forEach((selector,i) => one(selector).hidden = i !== scene);
    one(".chat-head").hidden = scene === 1;
    all(".float").forEach((img,i) => img.src = emoji(floats[scene][i]));
  }
  function step(dir) { showScene(Number(hero.dataset.scene) + dir); }
  dots.forEach(dot => dot.onclick = () => showScene(Number(dot.dataset.go)));
  all("[data-dir]").forEach(b => b.onclick = () => step(Number(b.dataset.dir)));
  one(".controls").addEventListener("keydown", e => {
    if (e.key === "ArrowRight" || e.key === "ArrowLeft") {
      e.preventDefault();
      step(e.key === "ArrowRight" ? 1 : -1);
      dots[Number(hero.dataset.scene)].focus();
    }
  });
  let start;
  hero.addEventListener("touchstart", e => {
    start = e.touches.length === 1 && !e.target.closest("a,button") ? e.touches[0] : null;
  }, {passive:true});
  hero.addEventListener("touchend", e => {
    if (!start) return;
    const dx = start.clientX - e.changedTouches[0].clientX;
    const dy = start.clientY - e.changedTouches[0].clientY;
    if (Math.abs(dx) > Math.max(50, Math.abs(dy)*1.6)) step(Math.sign(dx));
    start = null;
  }, {passive:true});

  // Only render screenshots captured from test clients. Fetch the selected
  // theme and screen on demand, leaving the other seven files unloaded.
  const stage = one(".view-stage");
  const shot = one("#app-screen");
  const viewer = one("#viewer");
  const views = {
    chat: "Переписка с Аней в Nexus Desktop",
    round: "Видеокружок в чате Nexus Desktop",
    stickers: "Панель стикеров Nexus на симуляторе iPhone",
    calls: "История звонков в Nexus Desktop"
  };
  function updateShot() {
    const key = stage.dataset.current;
    shot.alt = views[key];
    shot.src = "assets/tour/" + key + "-" + html.dataset.theme + ".webp";
    one("#client-name").textContent = key === "stickers" ? "Nexus для iOS" : "Nexus Desktop";
  }
  function selectView(key) {
    stage.dataset.current = key;
    all("[data-view]").forEach(b => b.setAttribute("aria-pressed", String(b.dataset.view === key)));
    all("[data-copy]").forEach(el => el.hidden = el.dataset.copy !== key);
    updateShot();
  }
  all("[data-view]").forEach(btn => btn.onclick = () => selectView(btn.dataset.view));
  one("#enlarge").onclick = () => {
    const big = one("img", viewer);
    big.alt = shot.alt;
    big.src = shot.src;
    viewer.showModal();
  };
  viewer.onclick = e => { if (e.target === viewer) viewer.close(); };
  updateShot();

  // Local illustration, separate from the messenger and its MLS protocol.
  // Never send text, ciphertext or key material to any endpoint.
  const protection = one("#security");
  const bubble = one(".safe-bubble span");
  const example = bubble.textContent;
  const explanation = one(".safe-explanation p");
  const steps = [
    [explanation.textContent, "Зашифровать"],
    ["Сервер передаёт зашифрованные данные. Ему доступны служебные сведения, например время и размер сообщения.", "Расшифровать"],
    ["Устройство Ани расшифровывает сообщение своим ключом. Теперь Аня может прочитать текст.", "Повторить"]
  ];
  let envelope;
  async function localExample() {
    const key = await crypto.subtle.generateKey({name:"AES-GCM",length:256}, false, ["encrypt","decrypt"]);
    const algorithm = {name:"AES-GCM", iv:crypto.getRandomValues(new Uint8Array(12))};
    const bytes = await crypto.subtle.encrypt(algorithm, key, new TextEncoder().encode(example));
    return {
      preview: btoa(String.fromCharCode(...new Uint8Array(bytes))).slice(0,16) + "…",
      open: async () => new TextDecoder().decode(await crypto.subtle.decrypt(algorithm,key,bytes))
    };
  }
  async function displayStep(step) {
    protection.dataset.step = step;
    all("[data-step-to]").forEach(b => b.setAttribute("aria-pressed",String(Number(b.dataset.stepTo) === step)));
    explanation.textContent = steps[step][0];
    one(".next-step").textContent = steps[step][1];
    if (step === 0) {
      envelope = undefined;
      bubble.textContent = example;
      return;
    }
    bubble.textContent = "…";
    // On insecure origins or browsers without Web Crypto use labels only.
    try {
      envelope ??= localExample();
      const sealed = await envelope;
      const text = step === 1 ? sealed.preview : await sealed.open();
      if (Number(protection.dataset.step) === step) bubble.textContent = text;
    } catch {
      if (Number(protection.dataset.step) === step) {
        bubble.textContent = step === 1 ? "Шифротекст" : "Текст у получателя";
        explanation.textContent += " В этом браузере показана только схема.";
      }
    }
  }
  all("[data-step-to]").forEach(b => b.onclick = () => displayStep(Number(b.dataset.stepTo)));
  one(".next-step").onclick = () => displayStep((Number(protection.dataset.step)+1)%3);

  // Observe only the banner, with a single compositor transform per frame.
  const reduce = matchMedia("(prefers-reduced-motion: reduce)");
  const alps = one(".alps");
  let visible = true;
  let frame = 0;
  function parallax() {
    frame = 0;
    if (reduce.matches || !visible) return;
    const rect = hero.getBoundingClientRect();
    const travel = Math.max(0, Math.min(-rect.top/rect.height, 1));
    alps.style.translate = "0 " + (travel*5).toFixed(2) + "%";
  }
  function scheduleParallax() {
    if (!frame && visible && !reduce.matches) frame = requestAnimationFrame(parallax);
  }
  if ("IntersectionObserver" in window) {
    new IntersectionObserver(([entry]) => {
      visible = entry.isIntersecting;
      hero.classList.toggle("paused", !visible);
      scheduleParallax();
    }).observe(hero);
  }
  reduce.addEventListener("change", () => {
    alps.style.removeProperty("translate");
    scheduleParallax();
  });
  window.addEventListener("scroll", scheduleParallax, {passive:true});
  window.addEventListener("resize", scheduleParallax);
  scheduleParallax();

  const popup = one("#popup");
  const modalArt = one(".modal-art");
  const modalActions = one(".modal-actions");
  function element(tag, label, cls) {
    const el = document.createElement(tag);
    el.textContent = label;
    if (cls) el.className = cls;
    return el;
  }
  function openModal(title, text, visual, action) {
    one("#modal-heading").textContent = title;
    one("p", popup).textContent = text;
    modalArt.replaceChildren(visual);
    modalActions.replaceChildren(action);
    popup.showModal();
  }
  popup.onclick = e => {
    if (e.target !== popup) return;
    const box = popup.getBoundingClientRect();
    if (e.clientX < box.left || e.clientX > box.right || e.clientY < box.top || e.clientY > box.bottom) popup.close();
  };
  function picture(name) {
    const img = new Image();
    img.src = emoji(name);
    img.alt = "";
    return img;
  }
  function copyButton(value, label) {
    const button = element("button", label);
    button.onclick = async () => {
      try {
        await navigator.clipboard.writeText(value);
        button.textContent = "Скопировано";
        setTimeout(() => button.textContent = label, 2200);
      } catch {
        const input = element("input", "");
        input.value = value;
        input.readOnly = true;
        input.setAttribute("aria-label", "Выделенный текст для копирования");
        button.replaceWith(input);
        input.select();
      }
    };
    return button;
  }
  one("[data-qr]").onclick = () => {
    const url = one('link[rel="canonical"]').href + "#download";
    // The local generator returns an SVG fragment without its own namespace.
    const dest = document.createElement("div");
    dest.innerHTML = NXQR.svg(url);
    const copy = copyButton(url, "Скопировать ссылку");
    copy.className = "pill primary";
    openModal("Открыть на телефоне", "Наведите камеру на QR-код, чтобы перейти на официальный сайт Nexus к выбору версии.",dest.firstElementChild,copy);
  };
  const features = {
    chat:["lock","Личные чаты","В личной переписке сообщения и вложения защищены сквозным шифрованием. Отправьте фото с подписью, запишите голосовое или сохраните заметку в «Избранном».",0],
    calls:["bubble","Звонки и видео","На телефоне откройте диалог и нажмите на телефон или камеру вверху чата. В Windows пока доступна история звонков.",1],
    emoji:["love","Живые стикеры","Нажмите на смайлик в поле ввода. Откройте каталог через «+», найдите набор и добавьте его. Любимые стикеры можно отметить долгим нажатием.",2],
    devices:["rocket","Берите Nexus с собой","Используйте приложение на Android, iPhone или компьютере с Windows. Перед входом на другом устройстве сохраните ключ восстановления в надёжном месте.",null]
  };
  all("[data-detail]").forEach(btn => {
    btn.setAttribute("aria-haspopup", "dialog");
    btn.onclick = () => {
      const [art,title,body,scene] = features[btn.dataset.detail];
      const action = element("button", scene === null ? "Выбрать платформу" : "Посмотреть в Nexus", "pill primary");
      action.onclick = () => {
        popup.close();
        if (scene !== null) selectView(["chat","calls","stickers"][scene]);
        const target = one(scene === null ? "#download" : "#tour");
        target.tabIndex = -1;
        target.focus({preventScroll:true});
        target.scrollIntoView();
      };
      openModal(title,body,picture(art),action);
    };
  });

  // Suggest by OS only. Do not query high-entropy hardware hints or trigger a download.
  function suggestPlatform() {
    const ua = navigator.userAgent;
    const os = navigator.userAgentData?.platform || navigator.platform;
    let id;
    if (/Windows Phone/i.test(ua)) return;
    if (/Android/i.test(ua) || os === "Android") id = "android";
    else if (/iPhone|iPad|iPod/i.test(ua) || (/Mac/.test(os) && navigator.maxTouchPoints > 1)) id = "ios";
    else if (/Windows NT/i.test(ua) || /^Win/.test(os)) id = "windows";
    if (!id) return;
    const card = one('[data-platform="'+id+'"]');
    card.parentElement.prepend(card);
    card.classList.add("suggested");
    const osName = one("h3",card).textContent;
    one(".downloads>p").textContent = "Похоже, у вас " + osName + ". Проверьте требования перед установкой.";
    one(".hero-buttons a").lastChild.textContent = " Скачать для " + osName;
    card.prepend(element("span","Ваша платформа","os-label"));
  }
  suggestPlatform();

  // Release files must be named, same-origin local binaries. Never follow a URL
  // supplied in the manifest or mistake an HTML error page for an installer.
  const formats = {
    android: [/^nexus-android-[\w.-]+\.apk$/i, "Скачать APK"],
    ios: [/^nexus-[\w.-]+\.ipa$/i, "Скачать IPA"],
    windows: [/^nexus-[\w.-]+\.exe$/i, "Скачать EXE"]
  };
  async function release(card, meta) {
    const id = card.dataset.platform;
    const [valid, label] = formats[id];
    const dest = one(".distribution",card);
    try {
      if (!meta || !valid.test(meta.file) || !/^[0-9a-f]{64}$/i.test(meta.sha256) ||
          !Number.isSafeInteger(meta.size_bytes) || meta.size_bytes < 1) throw Error();
      const path = "download/" + meta.file;
      if (location.protocol !== "file:") {
        const response = await fetch(path,{method:"HEAD",redirect:"error",cache:"no-cache"});
        const size = response.headers.get("content-length");
        if (!response.ok || /text\/html/.test(response.headers.get("content-type")) ||
            (size && Number(size) !== meta.size_bytes)) throw Error();
      }
      const filename = element("span", meta.version + (meta.build ? " ("+meta.build+")" : "") + " · " + Math.round(meta.size_bytes / 1048576) + " МБ");
      const link = element("a",label,"pill primary");
      link.href = path;
      link.download = meta.file;
      link.prepend(one(".actions .ico-down").cloneNode(true));
      let action = link;
      if (id !== "android") {
        action = element("button",label,"pill primary");
        action.prepend(one(".actions .ico-down").cloneNode(true));
        action.onclick = () => {
          const info = id === "ios" ? "Тестовый IPA не подписан. Для установки на iPhone понадобится собственный сертификат. Установить приложение из App Store пока нельзя." : "Этот установщик для Windows x64 не подписан цифровым сертификатом. Перед запуском сверьте SHA-256 файла с указанной суммой.";
          link.onclick = () => popup.close();
          openModal("Тестовая версия",info,picture("rocket"),link);
        };
      }
      const details = element("details","");
      details.append(element("summary","Проверить SHA-256"),element("code",meta.sha256),copyButton(meta.sha256,"Скопировать SHA-256"));
      dest.replaceChildren(filename,action,details);
    } catch {
      const support = element("a","Уточнить у поддержки","pill primary");
      support.href = "mailto:nexus@zoomix-one.ru?subject=" + encodeURIComponent("Nexus для " + one("h3",card).textContent);
      dest.replaceChildren(element("span","Файл пока недоступен"),support);
    }
  }
  async function downloads() {
    let manifest = {};
    try {
      if (location.protocol === "file:") manifest = window.offlineReleases || {};
      else {
        const r = await fetch("download/version.json",{cache:"no-store"});
        if (r.ok) manifest = await r.json();
      }
    } finally {
      all("[data-platform]").forEach(card => release(card,card.dataset.platform === "android" ? manifest : manifest[card.dataset.platform]));
    }
  }
  downloads().catch(() => {});
})();
