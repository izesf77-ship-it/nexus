(function () {
  "use strict";

  var nav = document.getElementById("nav");
  var menuBtn = document.getElementById("menuBtn");

  // Solid nav background once the page scrolls past the hero headline.
  var onScroll = function () {
    if (window.scrollY > 12) nav.classList.add("scrolled");
    else nav.classList.remove("scrolled");
  };
  onScroll();
  window.addEventListener("scroll", onScroll, { passive: true });

  // Mobile menu: the same links, stacked under the bar.
  if (menuBtn) {
    menuBtn.addEventListener("click", function () {
      var open = nav.classList.toggle("open");
      menuBtn.setAttribute("aria-expanded", open ? "true" : "false");
      menuBtn.setAttribute("aria-label", open ? "Закрыть меню" : "Меню");
    });
    nav.addEventListener("click", function (e) {
      if (e.target.closest(".nav-links a")) {
        nav.classList.remove("open");
        menuBtn.setAttribute("aria-expanded", "false");
      }
    });
  }

  // Reveal on scroll. If IntersectionObserver is missing, show everything.
  var items = document.querySelectorAll(".reveal");
  if (!("IntersectionObserver" in window)) {
    items.forEach(function (el) {
      el.classList.add("in");
    });
  } else {
    var io = new IntersectionObserver(
      function (entries) {
        entries.forEach(function (entry) {
          if (!entry.isIntersecting) return;
          entry.target.classList.add("in");
          io.unobserve(entry.target);
        });
      },
      { rootMargin: "0px 0px -12% 0px", threshold: 0.08 }
    );
    items.forEach(function (el) {
      io.observe(el);
    });
  }

  // Keep the download card honest: version.json is written by the deploy
  // script from the actual APK, so size and hash never drift from the file.
  fetch("download/version.json", { cache: "no-store" })
    .then(function (r) {
      return r.ok ? r.json() : null;
    })
    .then(function (v) {
      if (!v) return;
      document.querySelectorAll("[data-apk-size]").forEach(function (el) {
        el.textContent = v.size_human || el.textContent;
      });
      document.querySelectorAll("[data-apk-version]").forEach(function (el) {
        el.textContent = v.version || el.textContent;
      });
      document.querySelectorAll("[data-apk-build]").forEach(function (el) {
        el.textContent = v.build || el.textContent;
      });
      document.querySelectorAll("[data-apk-sha]").forEach(function (el) {
        el.textContent = v.sha256 || el.textContent;
      });
      var link = document.getElementById("apkLink");
      if (link && v.file) link.setAttribute("href", "download/" + v.file);
    })
    .catch(function () {
      /* static values in the markup remain */
    });

  // The year in the footer is static in markup; nothing to do here.
})();
