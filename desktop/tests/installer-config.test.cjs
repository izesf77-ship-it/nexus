'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const root = path.resolve(__dirname, '..');
const { build } = require('../package.json');
const asset = name => fs.readFileSync(path.resolve(root, name));

test('installer remains an assisted current-user-default upgrade-compatible NSIS wizard', () => {
  const n = build.nsis;
  assert.equal(build.appId, 'ru.zoomix.nexus.desktop');
  assert.equal(build.productName, 'Nexus Desktop');
  assert.equal(n.oneClick, false);
  assert.equal(n.perMachine, false);
  assert.equal(n.selectPerMachineByDefault, false);
  assert.equal(n.allowElevation, true); // only if all users is chosen, not required for current user
  assert.equal(n.allowToChangeInstallationDirectory, true);
  assert.equal(n.createDesktopShortcut, true);
  assert.equal(n.createStartMenuShortcut, true);
  assert.equal(n.uninstallDisplayName, 'Nexus Desktop');
  assert.equal(n.deleteAppDataOnUninstall, false);
  assert.equal(n.runAfterFinish, true);
  assert.equal(n.multiLanguageInstaller, true);
  assert.equal(n.displayLanguageSelector, false);
  assert.deepEqual(build.win.target, [{ target: 'nsis', arch: ['x64'] }]);
  assert.equal(build.win.artifactName, 'Nexus-Desktop-Setup-${version}-${arch}.${ext}');
});

test('branded images use native MUI bitmap dimensions/format and original application icon', () => {
  const n = build.nsis;
  for (const [option, width, height] of [
    ['installerHeader',150,57], ['installerSidebar',164,314], ['uninstallerSidebar',164,314],
  ]) {
    const b = asset(n[option]);
    assert.equal(b.toString('ascii', 0, 2), 'BM', option);
    assert.equal(b.readUInt32LE(2), b.length, option);
    assert.ok(b.readUInt32LE(14) >= 40, option);
    assert.equal(b.readInt32LE(18), width, option);
    assert.equal(b.readInt32LE(22), height, option);
    assert.equal(b.readUInt16LE(26), 1, option);
    assert.equal(b.readUInt16LE(28), 24, option);
    assert.equal(b.readUInt32LE(30), 0, option); // BI_RGB, uncompressed
    assert.ok(b.readUInt32LE(10) + Math.ceil(width * 3 / 4) * 4 * height <= b.length, option);
  }
  assert.equal(n.installerIcon, build.win.icon);
  assert.equal(n.uninstallerIcon, build.win.icon);
  const icon = asset(build.win.icon);
  assert.equal(icon.readUInt16LE(0), 0);
  assert.equal(icon.readUInt16LE(2), 1);
  assert.ok(icon.readUInt16LE(4) > 0);
});

test('custom welcome delegates to the stock MUI wizard, skipping updater page and overriding no install code', () => {
  const n = build.nsis;
  const lines = asset(n.include).toString('utf8').split(/\r?\n/).map(x=>x.trim()).filter(x=>x&&!x.startsWith(';'));
  assert.deepEqual(lines, ['!macro customWelcomePage', '!insertmacro skipPageIfUpdated', '!insertmacro MUI_PAGE_WELCOME', '!macroend']);
});
