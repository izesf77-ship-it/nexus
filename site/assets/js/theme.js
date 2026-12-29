(() => {
  let saved;
  try { saved = localStorage.getItem('nexus-site-theme'); } catch {}
  const dark = saved === 'dark' || (saved !== 'light' && matchMedia('(prefers-color-scheme: dark)').matches);
  document.documentElement.dataset.theme = dark ? 'dark' : 'light';
  const color = document.querySelector('meta[name="theme-color"]');
  if (color && dark) color.content = '#0b0d14';
})();
