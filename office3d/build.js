'use strict';
const path = require('path');
const esbuild = require('esbuild');

async function build(outfile) {
  try {
    await esbuild.build({
      entryPoints: [path.join(__dirname, 'src', 'main.js')], outfile, bundle: true, format: 'iife',
      platform: 'browser', target: ['es2020'], minify: true, treeShaking: true, sourcemap: false,
      legalComments: 'eof', charset: 'utf8', logLevel: 'silent'
    });
  } finally { await esbuild.stop(); }
}

if (require.main === module) build(process.argv[2] || path.join(__dirname, '..', 'extension', 'media', 'office3d.js')).catch((error) => { console.error(error); process.exitCode = 1; });
module.exports = build;
