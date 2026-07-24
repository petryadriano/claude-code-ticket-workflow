import { defineConfig } from '@playwright/test';
import * as dotenv from 'dotenv';

dotenv.config({ path: `${__dirname}/.env` });

// Evidence-grade defaults: full trace always (reviewers replay what the agent saw),
// HTML + JSON reports, single worker (shared target-environment data — never parallelize).
// Browser/UI projects (baseURL + storageState) arrive with the UI pilot.
export default defineConfig({
  testDir: './tests',
  outputDir: './test-results',
  timeout: 60_000,
  expect: { timeout: 10_000 },
  use: {
    trace: 'on',
    ignoreHTTPSErrors: true, // local dev certs
    // Bound every action/navigation independently of the test timeout — a spec that raises its
    // own test.setTimeout() (a long multi-stage scenario) would otherwise let a single stuck
    // click/goto retry silently for the whole test timeout (observed: 20-minute silent hangs).
    actionTimeout: 20_000,
    navigationTimeout: 60_000,
  },
  reporter: [
    ['list'],
    ['html', { outputFolder: './playwright-report', open: 'never' }],
    ['json', { outputFile: './report.json' }],
  ],
  workers: 1,
});
