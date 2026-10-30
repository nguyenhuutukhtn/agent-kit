'use strict';
const path = require('path');
const esbuild = require('esbuild');

function build(outfile) {
  esbuild.buildSync({
    entryPoints: [path.join(__dirname, 'src', 'main.js')], outfile, bundle: true, format: 'iife',
    platform: 'browser', target: ['es2020'], minify: true, treeShaking: true, sourcemap: false,
    legalComments: 'eof', charset: 'utf8', logLevel: 'silent'
  });
}

if (require.main === module) build(process.argv[2] || path.join(__dirname, '..', 'extension', 'media', 'office3d.js'));
module.exports = build;
