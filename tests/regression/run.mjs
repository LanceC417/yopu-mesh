import { runSuite } from './harness.mjs';
import { tests as connectTests } from './connect.test.mjs';
import { tests as identityTests } from './identity.test.mjs';
import { tests as credentialTests } from './credentials.test.mjs';
import { tests as loginTests } from './login.test.mjs';
import { tests as backgroundTests } from './background.test.mjs';
import { tests as deviceTests } from './devices.test.mjs';
import { tests as feedbackTests } from './device-feedback.test.mjs';
import { tests as round2Tests } from './round2.test.mjs';

const suites = [
  { name: 'connect', tests: connectTests },
  { name: 'identity', tests: identityTests },
  { name: 'credentials', tests: credentialTests },
  { name: 'login', tests: loginTests },
  { name: 'background', tests: backgroundTests },
  { name: 'devices', tests: deviceTests },
  { name: 'feedback', tests: feedbackTests },
  { name: 'round2', tests: round2Tests }
];

let totalFailures = 0;
for (const suite of suites) {
  totalFailures += await runSuite(suite.name, suite.tests);
}
process.exitCode = totalFailures > 0 ? 1 : 0;
