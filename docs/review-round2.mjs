// 在仓库根目录执行 node docs/review-round2.mjs，复用正式套件中的原 15 个案例。
import {runSuite} from '../tests/regression/harness.mjs'
import {tests} from '../tests/regression/round2.test.mjs'
const cases = tests.filter(t => /^N(0[1-9]|1[0-5]) /.test(t.name))
if (cases.length !== 15) throw new Error('审核用例缺失')
process.exitCode = (await runSuite('round2', cases)) ? 1 : 0
