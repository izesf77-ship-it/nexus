import {defineConfig} from '@playwright/test';
const binary=process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE;
const port=process.env.NEXUS_TEST_PORT||'4173';
export default defineConfig({testDir:'./tests',testMatch:'*.spec.ts',workers:1,timeout:30_000,use:{baseURL:`http://127.0.0.1:${port}`,headless:true,launchOptions:binary?{executablePath:binary,args:['--no-sandbox','--disable-dev-shm-usage','--disable-gpu','--single-process']}:{},trace:'retain-on-failure'},webServer:{command:`npm run preview -- --port ${port} --strictPort`,url:`http://127.0.0.1:${port}`,reuseExistingServer:!process.env.CI,timeout:30_000},reporter:[['list'],['json',{outputFile:'evidence/ui-results.json'}]]});
