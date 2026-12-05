const fs = require('node:fs');
const p = process.argv[2];
const fd = fs.openSync(p, 'r');
const first = Buffer.alloc(16);
fs.readSync(fd, first, 0, first.length, 0);
const headerSize = first.readUInt32LE(4);
const jsonSize = first.readUInt32LE(12);
const header = Buffer.alloc(jsonSize);
fs.readSync(fd, header, 0, jsonSize, 16);
const contents = JSON.parse(header.toString('utf8'));
function walk(files, base) {
  for (const [name, info] of Object.entries(files)) {
    const file = base + '/' + name;
    if (info.files) {walk(info.files, file);continue;}
    if (info.unpacked || info.size > 25e6 || !file.endsWith('.js')) continue;
    const bytes = Buffer.alloc(info.size);
    fs.readSync(fd, bytes, 0, info.size, 8 + headerSize + Number(info.offset));
    const js = bytes.toString('utf8');
    const keys = ['Switch provider', 'Set as current provider', 'modelProvider/list', 'modelProviderMiddleware'];
    for (const key of new Set(keys)) {
      const pos = js.indexOf(key);
      if (pos < 0) continue;
      const before = key==='modelProvider/list'?140:260;
      const after = key==='modelProvider/list'?160:400;
      process.stdout.write(file + ' ' + js.slice(Math.max(0,pos-before),pos+after) + '\n');
    }
  }
}
walk(contents.files,'');
