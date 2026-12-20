// MLSDirectResetLog stores the last reset sequence per chat. Verify its
// inputs and encoding before excluding just these two preferences accesses.
export function checkResetSequences(mls, app) {
  const clean = mls.replace(/\/\/.*$/gm, '').replace(/\s+/g, ' ');
  const read = 'UserDefaults.standard.data(forKey: defaultsKey)';
  const write = 'UserDefaults.standard.set(data, forKey: defaultsKey)';
  const required = [
    'enum MLSDirectResetLog { private static let defaultsKey = "nexus.mls.directResetSeq"',
    'private static func all() -> [String: Int64] { guard let data = ' + read +
      ', let value = try? JSONDecoder().decode([String: Int64].self, from: data) else { return [:] } return value }',
    'static func record(_ seq: Int64, for chatID: String) { guard seq > 0 else { return } ' +
      'var map = all() guard seq > (map[chatID] ?? 0) else { return } map[chatID] = seq ' +
      'if let data = try? JSONEncoder().encode(map) { ' + write + ' } }',
  ];
  if (!required.every(part => clean.includes(part))) {
    throw new Error('Review MLSDirectResetLog: expected only a chat ID to reset sequence map');
  }
  for (const source of [mls, app]) {
    const calls = source.replace(/\/\/.*$/gm, '').match(/MLSDirectResetLog\.record\b.*/g) ?? [];
    if (!calls.length || calls.some(call =>
      !/^MLSDirectResetLog\.record\((?:commitResult|item)\.chatSeq, for: (?:chat\.id|chatId)\)\s*$/.test(call))) {
      throw new Error('Unexpected reset log input, expected only chat sequence and chat ID');
    }
  }
  const remaining = clean.replace(read, '').replace(write, '');
  if (/UserDefaults/i.test(remaining)) throw new Error('Unexpected preferences access in MLSChat');
  return remaining;
}
