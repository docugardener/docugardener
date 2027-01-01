import { defineConfig } from 'vitest/config'
import react from '@vitejs/plugin-react'
import path from 'path'

export default defineConfig({
    plugins: [react()],
    test: {
        environment: 'jsdom',
        globals: true,
        // Node 25+ defines its own global localStorage (undefined without a backing
        // file), which hides jsdom's. Turn it off in test workers. Needs Node 22.4+.
        execArgv: ['--no-experimental-webstorage'],
        setupFiles: ['./vitest.setup.ts'],
        exclude: ['node_modules', 'e2e/**', '.next/**'],
        coverage: {
            provider: 'v8',
            reporter: ['text', 'json', 'json-summary', 'html'],
            thresholds: {
                lines: 70,
                functions: 70,
                branches: 60,
                statements: 70,
            },
            exclude: [
                'node_modules/**',
                'e2e/**',
                '**/*.d.ts',
                '**/*.config.*',
                'vitest.setup.ts',
                'scripts/**',
            ],
        },
    },
    resolve: {
        alias: {
            '@': path.resolve(__dirname, './'),
        },
    },
})
