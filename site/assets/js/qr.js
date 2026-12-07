/* ============================================================
   QR-код для страницы-приглашения.
   Порт общего NXQRCode (Swift) на JavaScript: тот же байтовый
   режим, уровень M, версии 1–10 и выбор маски по штрафу.
   Никаких внешних сервисов — ссылка не уходит третьим лицам.
   ============================================================ */
(function (global) {
  "use strict";

  var EXP = new Array(512);
  var LOG = new Array(256);
  (function () {
    var value = 1;
    for (var i = 0; i < 255; i++) {
      EXP[i] = value;
      LOG[value] = i;
      value <<= 1;
      if (value & 0x100) value ^= 0x11d;
    }
    for (var j = 255; j < 512; j++) EXP[j] = EXP[j - 255];
  })();

  function mul(a, b) {
    if (a === 0 || b === 0) return 0;
    return EXP[LOG[a] + LOG[b]];
  }

  function dataCodewords(version) {
    return [0, 16, 28, 44, 64, 86, 108, 124, 154, 182, 216][version] || 0;
  }

  function blockLayout(version) {
    var table = {
      1: [10, [[1, 16]]],
      2: [16, [[1, 28]]],
      3: [26, [[1, 44]]],
      4: [18, [[2, 32]]],
      5: [24, [[2, 43]]],
      6: [16, [[4, 27]]],
      7: [18, [[4, 31]]],
      8: [22, [[2, 38], [2, 39]]],
      9: [22, [[3, 36], [2, 37]]],
      10: [26, [[4, 43], [1, 44]]]
    };
    return table[version];
  }

  function alignmentCenters(version) {
    return {
      1: [], 2: [6, 18], 3: [6, 22], 4: [6, 26], 5: [6, 30],
      6: [6, 34], 7: [6, 22, 38], 8: [6, 24, 42], 9: [6, 26, 46], 10: [6, 28, 50]
    }[version] || [];
  }

  function smallestVersion(count) {
    for (var version = 1; version <= 10; version++) {
      var header = 4 + (version <= 9 ? 8 : 16);
      if (header + count * 8 <= dataCodewords(version) * 8) return version;
    }
    return 0;
  }

  function encodeData(bytes, version) {
    var bits = [];
    function append(value, count) {
      for (var shift = count - 1; shift >= 0; shift--) bits.push((value >> shift) & 1);
    }
    append(4, 4);
    append(bytes.length, version <= 9 ? 8 : 16);
    for (var i = 0; i < bytes.length; i++) append(bytes[i], 8);

    var capacity = dataCodewords(version) * 8;
    var terminator = Math.min(4, capacity - bits.length);
    append(0, terminator);
    while (bits.length % 8 !== 0) bits.push(0);

    var words = [];
    for (var index = 0; index < bits.length; index += 8) {
      var value = 0;
      for (var offset = 0; offset < 8; offset++) value = (value << 1) | bits[index + offset];
      words.push(value);
    }
    var pad = 0xec;
    while (words.length < dataCodewords(version)) {
      words.push(pad);
      pad = pad === 0xec ? 0x11 : 0xec;
    }
    return words;
  }

  function reedSolomon(data, ecCount) {
    var generator = [1];
    for (var i = 0; i < ecCount; i++) {
      var next = new Array(generator.length + 1).fill(0);
      for (var p = 0; p < generator.length; p++) {
        next[p] ^= generator[p];
        next[p + 1] ^= mul(generator[p], EXP[i]);
      }
      generator = next;
    }
    var remainder = new Array(ecCount).fill(0);
    for (var d = 0; d < data.length; d++) {
      var factor = data[d] ^ remainder[0];
      remainder.shift();
      remainder.push(0);
      if (factor !== 0) {
        for (var k = 0; k < ecCount; k++) remainder[k] ^= mul(generator[k + 1], factor);
      }
    }
    return remainder;
  }

  function buildCodewords(text) {
    var bytes = [];
    for (var i = 0; i < text.length; i++) {
      var code = text.charCodeAt(i);
      if (code < 0x80) bytes.push(code);
      else if (code < 0x800) bytes.push(0xc0 | (code >> 6), 0x80 | (code & 0x3f));
      else bytes.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f));
    }
    var version = smallestVersion(bytes.length);
    if (!version) return null;

    var layout = blockLayout(version);
    var data = encodeData(bytes, version);
    var blocks = [];
    var offset = 0;
    layout[1].forEach(function (group) {
      for (var b = 0; b < group[0]; b++) {
        blocks.push({ data: data.slice(offset, offset + group[1]), ec: layout[0] });
        offset += group[1];
      }
    });
    var ecc = blocks.map(function (block) { return reedSolomon(block.data, block.ec); });

    var words = [];
    var maxData = Math.max.apply(null, blocks.map(function (b) { return b.data.length; }));
    for (var index = 0; index < maxData; index++) {
      blocks.forEach(function (block) {
        if (index < block.data.length) words.push(block.data[index]);
      });
    }
    for (var e = 0; e < layout[0]; e++) {
      ecc.forEach(function (block) {
        if (e < block.length) words.push(block[e]);
      });
    }
    return { version: version, words: words };
  }

  function matrix(text, forcedMask) {
    var built = buildCodewords(text);
    if (!built) return null;
    var version = built.version;
    var size = 17 + version * 4;
    var modules = [], reserved = [];
    for (var r = 0; r < size; r++) {
      modules.push(new Array(size).fill(false));
      reserved.push(new Array(size).fill(false));
    }

    function set(row, column, dark) {
      if (row < 0 || row >= size || column < 0 || column >= size) return;
      modules[row][column] = dark;
      reserved[row][column] = true;
    }

    for (var t = 0; t < size; t++) {
      set(6, t, t % 2 === 0);
      set(t, 6, t % 2 === 0);
    }

    [[0, 0], [0, size - 7], [size - 7, 0]].forEach(function (corner) {
      for (var dr = -1; dr <= 7; dr++) {
        for (var dc = -1; dc <= 7; dc++) {
          var rr = corner[0] + dr, cc = corner[1] + dc;
          if (rr < 0 || rr >= size || cc < 0 || cc >= size) continue;
          var ring = (dr >= 0 && dr <= 6 && (dc === 0 || dc === 6)) ||
                     (dc >= 0 && dc <= 6 && (dr === 0 || dr === 6));
          var core = dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4;
          set(rr, cc, ring || core);
        }
      }
    });

    var centers = alignmentCenters(version);
    centers.forEach(function (row, ri) {
      centers.forEach(function (column, ci) {
        var corner = (ri === 0 && ci === 0) ||
                     (ri === 0 && ci === centers.length - 1) ||
                     (ri === centers.length - 1 && ci === 0);
        if (corner) return;
        for (var dr = -2; dr <= 2; dr++) {
          for (var dc = -2; dc <= 2; dc++) {
            set(row + dr, column + dc, Math.max(Math.abs(dr), Math.abs(dc)) !== 1);
          }
        }
      });
    });

    for (var f = 0; f < 9; f++) {
      if (!reserved[8][f]) set(8, f, false);
      if (!reserved[f][8]) set(f, 8, false);
    }
    for (var g = 0; g < 8; g++) {
      set(8, size - 1 - g, false);
      set(size - 1 - g, 8, false);
    }
    set(size - 8, 8, true);

    if (version >= 7) {
      var bits = versionInformation(version);
      for (var v = 0; v < 18; v++) {
        var bit = ((bits >> v) & 1) === 1;
        var vr = Math.floor(v / 3), vc = v % 3;
        set(size - 11 + vc, vr, bit);
        set(vr, size - 11 + vc, bit);
      }
    }

    var bitIndex = 0;
    var total = built.words.length * 8;
    var upward = true;
    var column = size - 1;
    while (column > 0) {
      if (column === 6) column -= 1;
      for (var step = 0; step < size; step++) {
        var row = upward ? size - 1 - step : step;
        for (var o = 0; o < 2; o++) {
          var c2 = column - o;
          if (reserved[row][c2]) continue;
          var dark = false;
          if (bitIndex < total) {
            var word = built.words[Math.floor(bitIndex / 8)];
            dark = ((word >> (7 - (bitIndex % 8))) & 1) === 1;
            bitIndex++;
          }
          modules[row][c2] = dark;
        }
      }
      upward = !upward;
      column -= 2;
    }

    function applyMask(mask) {
      for (var row = 0; row < size; row++) {
        for (var col = 0; col < size; col++) {
          if (reserved[row][col]) continue;
          var invert;
          switch (mask) {
            case 0: invert = (row + col) % 2 === 0; break;
            case 1: invert = row % 2 === 0; break;
            case 2: invert = col % 3 === 0; break;
            case 3: invert = (row + col) % 3 === 0; break;
            case 4: invert = (Math.floor(row / 2) + Math.floor(col / 3)) % 2 === 0; break;
            case 5: invert = (row * col) % 2 + (row * col) % 3 === 0; break;
            case 6: invert = ((row * col) % 2 + (row * col) % 3) % 2 === 0; break;
            default: invert = ((row + col) % 2 + (row * col) % 3) % 2 === 0;
          }
          if (invert) modules[row][col] = !modules[row][col];
        }
      }
    }

    function drawFormat(mask) {
      var data = mask; // уровень M = 00
      var remainder = data;
      for (var i = 0; i < 10; i++) remainder = (remainder << 1) ^ ((remainder >> 9) * 0x537);
      var value = ((data << 10) | remainder) ^ 0x5412;
      for (var index = 0; index < 15; index++) {
        var bit = ((value >> (14 - index)) & 1) === 1;
        if (index < 6) set(8, index, bit);
        else if (index === 6) set(8, 7, bit);
        else if (index === 7) set(8, 8, bit);
        else if (index === 8) set(7, 8, bit);
        else set(14 - index, 8, bit);

        if (index < 7) set(size - 1 - index, 8, bit);
        else set(8, size - 15 + index, bit);
      }
    }

    function penalty() {
      var score = 0;
      for (var line = 0; line < size; line++) {
        var runRow = 1, runCol = 1;
        for (var i = 1; i < size; i++) {
          runRow = modules[line][i] === modules[line][i - 1] ? runRow + 1 : 1;
          runCol = modules[i][line] === modules[i - 1][line] ? runCol + 1 : 1;
          if (runRow === 5) score += 3; else if (runRow > 5) score += 1;
          if (runCol === 5) score += 3; else if (runCol > 5) score += 1;
        }
      }
      for (var r = 0; r < size - 1; r++) {
        for (var c = 0; c < size - 1; c++) {
          var value = modules[r][c];
          if (modules[r][c + 1] === value && modules[r + 1][c] === value && modules[r + 1][c + 1] === value) score += 3;
        }
      }
      var patternA = [1, 0, 1, 1, 1, 0, 1, 0, 0, 0, 0];
      var patternB = [0, 0, 0, 0, 1, 0, 1, 1, 1, 0, 1];
      function matches(line) {
        for (var start = 0; start <= size - 11; start++) {
          var okA = true, okB = true;
          for (var k = 0; k < 11; k++) {
            var v = line[start + k] ? 1 : 0;
            if (v !== patternA[k]) okA = false;
            if (v !== patternB[k]) okB = false;
          }
          if (okA || okB) return true;
        }
        return false;
      }
      for (var line2 = 0; line2 < size; line2++) {
        var rowLine = [], colLine = [];
        for (var j = 0; j < size; j++) {
          rowLine.push(modules[line2][j]);
          colLine.push(modules[j][line2]);
        }
        if (matches(rowLine)) score += 40;
        if (matches(colLine)) score += 40;
      }
      var dark = 0;
      for (var a = 0; a < size; a++) for (var b = 0; b < size; b++) if (modules[a][b]) dark++;
      score += Math.floor(Math.abs(Math.floor((dark * 100) / (size * size)) - 50) / 5) * 10;
      return score;
    }

    var best = null, bestScore = Infinity;
    var masks = forcedMask === undefined ? [0, 1, 2, 3, 4, 5, 6, 7] : [forcedMask];
    for (var mi = 0; mi < masks.length; mi++) {
      var mask = masks[mi];
      applyMask(mask);
      drawFormat(mask);
      var score = penalty();
      if (score < bestScore) {
        bestScore = score;
        best = modules.map(function (row) { return row.slice(); });
      }
      applyMask(mask); // XOR twice returns the original data modules
    }
    return best;
  }

  function versionInformation(version) {
    var remainder = version;
    for (var i = 0; i < 12; i++) remainder = (remainder << 1) ^ ((remainder >> 11) * 0x1f25);
    return (version << 12) | remainder;
  }

  function svg(text, size) {
    var m = matrix(text);
    if (!m) return "";
    var count = m.length;
    var quiet = 2;
    var total = count + quiet * 2;
    var parts = [];
    for (var row = 0; row < count; row++) {
      for (var col = 0; col < count; col++) {
        if (!m[row][col]) continue;
        parts.push("M" + (col + quiet) + " " + (row + quiet) + "h1v1h-1z");
      }
    }
    return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ' + total + " " + total +
      '" shape-rendering="crispEdges" role="img" aria-label="QR-код"><rect width="' + total +
      '" height="' + total + '" fill="#fff"/><path d="' + parts.join("") + '" fill="#000"/></svg>';
  }

  global.NXQR = { matrix: matrix, svg: svg };
})(typeof window !== "undefined" ? window : globalThis);
