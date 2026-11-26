'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { createRequire } = require('node:module');
const test = require('node:test');
const vm = require('node:vm');

const runner = path.resolve(__dirname, '../scripts/test-unit.cjs');
const source = fs.readFileSync(runner, 'utf8');
const runnerRequire = createRequire(runner);

/** 独立于Jest启动器运行；替换其启动边界，保留真实子进程结果和临时配置清理。 */
function exercise(start, verify) {
  const directories = [];
  const errors = [];
  const childProcess = { execPath: process.execPath, env: process.env, exitCode: undefined };
  const context = {
    __dirname: path.dirname(runner),
    process: childProcess,
    console: { error: message => errors.push(message) },
    require(name) {
      if (name === 'node:fs') return {
        ...fs,
        mkdtempSync(prefix) {
          const directory = fs.mkdtempSync(prefix);
          directories.push(directory);
          return directory;
        },
      };
      if (name === 'node:child_process') return {
        spawnSync(command, args, options) {
          assert.equal(command, process.execPath);
          const config = args[args.indexOf('--config') + 1];
          assert.ok(fs.existsSync(config), 'test configuration must exist before launch');
          return start(config, options);
        },
      };
      return runnerRequire(name);
    },
  };
  try {
    verify(() => vm.runInNewContext(source, context, { filename: runner }), childProcess, errors);
  } finally {
    assert.equal(directories.length, 1);
    for (const directory of directories) {
      assert.equal(fs.existsSync(directory), false, 'runner must remove its temporary configuration');
    }
  }
}

function expectExit(start, expected, abnormal = false) {
  exercise(start, (run, childProcess, errors) => {
    run();
    assert.equal(childProcess.exitCode, expected);
    assert.equal(errors.length, abnormal ? 1 : 0);
  });
}

for (const code of [0, 1, 7]) {
  test(`preserves a real child exit code ${code}`, () => {
    expectExit(() => spawnSync(process.execPath, ['-e', `process.exit(${code})`]), code);
  });
}

for (const signal of ['SIGTERM', 'SIGKILL']) {
  test(`rejects a real child terminated by ${signal}`, () => {
    expectExit(() => {
      const result = spawnSync(process.execPath, ['-e', `process.kill(process.pid, '${signal}')`]);
      assert.equal(result.status, null);
      assert.equal(result.signal, signal);
      return result;
    }, 1, true);
  });
}

test('rejects a real launch failure', () => {
  expectExit(config => {
    const result = spawnSync(path.join(path.dirname(config), 'missing-test-executable'), []);
    assert.equal(result.error.code, 'ENOENT');
    return result;
  }, 1, true);
});

for (const [label, result] of [
  ['null status', { status: null }],
  ['missing status', {}],
  ['non-finite status', { status: NaN }],
  ['fractional status', { status: 1.5 }],
  ['launch error with zero status', { status: 0, error: { code: 'EAGAIN' } }],
  ['signal with zero status', { status: 0, signal: 'SIGTERM' }],
]) {
  test(`fails closed for ${label}`, () => expectExit(() => result, 1, true));
}

test('cleans configuration when starting the child throws', () => {
  exercise(() => { throw new Error('local injected start failure'); }, run => {
    assert.throws(run, /local injected start failure/);
  });
});
