import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import starlightLlmsTxt from 'starlight-llms-txt';
import { readFileSync } from 'node:fs';

// Canonical Skein grammar lives in editors/vscode/ — single source of truth
// for the VS Code extension, docs site, and any future editor integrations.
const skeinGrammarRaw = JSON.parse(
  readFileSync(new URL('../../editors/vscode/skein.tmLanguage.json', import.meta.url), 'utf-8')
);
const skeinGrammar = { ...skeinGrammarRaw, name: 'skein' };

export default defineConfig({
  site: 'https://kormie.github.io',
  base: '/Skein/',
  integrations: [
    starlight({
      expressiveCode: {
        shiki: {
          langs: [skeinGrammar],
        },
      },
      title: 'Skein',
      logo: {
        src: './src/assets/logo.svg',
      },
      customCss: [
        './src/styles/custom.css',
      ],
      plugins: [
        starlightLlmsTxt({ projectName: 'Skein' }),
      ],
      social: [
        { icon: 'github', label: 'GitHub', href: 'https://github.com/kormie/Skein' },
      ],
      // First what you need to write Skein, then how Skein itself is made.
      sidebar: [
        {
          label: 'Getting Started',
          items: [
            { label: 'Overview', slug: 'getting-started/overview' },
            { label: 'Quickstart', slug: 'getting-started/quickstart' },
          ],
        },
        {
          label: 'Language',
          items: [
            { label: 'Syntax', slug: 'language/syntax' },
            { label: 'Types', slug: 'language/types' },
            { label: 'Expressions', slug: 'language/expressions' },
            { label: 'Modules & Functions', slug: 'language/modules-and-functions' },
            { label: 'Capabilities & Effects', slug: 'language/capabilities-and-effects' },
            { label: 'Handlers', slug: 'language/handlers' },
            { label: 'Agents', slug: 'language/agents' },
            { label: 'Tools', slug: 'language/tools' },
            { label: 'Supervisors', slug: 'language/supervisors' },
            { label: 'Testing', slug: 'language/testing' },
          ],
        },
        {
          label: 'Reference',
          items: [
            { label: 'Agent Primer', slug: 'reference/agent-primer' },
            { label: 'Standard Library', slug: 'reference/stdlib' },
            { label: 'Errors', slug: 'compiler/errors' },
            { label: 'Local Models for Dev', slug: 'runtime/local-models' },
            { label: 'JSON Output (--json)', slug: 'reference/json-output' },
          ],
        },
        {
          label: 'Editor Support',
          items: [
            { label: 'VS Code Extension', slug: 'editor/vscode' },
            { label: 'Language Server (LSP)', slug: 'editor/language-server' },
            { label: 'MCP Server', slug: 'editor/mcp-server' },
          ],
        },
        {
          label: 'Status',
          items: [
            { label: 'Stability and Versions', slug: 'reference/stability' },
            { label: 'Roadmap', slug: 'roadmap/overview' },
            { label: 'Writability Benchmark', slug: 'reference/writability-benchmark' },
          ],
        },
        {
          label: 'How Skein Is Made',
          items: [
            { label: 'Development', slug: 'contributing/development' },
            { label: 'Project Structure', slug: 'getting-started/project-structure' },
            { label: 'Compiler Pipeline', slug: 'compiler/pipeline' },
            { label: 'Lexer', slug: 'compiler/lexer' },
            { label: 'Parser', slug: 'compiler/parser' },
            { label: 'Code Generation', slug: 'compiler/codegen' },
            { label: 'Runtime', slug: 'runtime/overview' },
            { label: 'Agents at Run Time', slug: 'runtime/agents' },
            { label: 'Storage', slug: 'runtime/storage' },
            { label: 'Unit Tests', slug: 'testing/unit-tests' },
            { label: 'Property Tests', slug: 'testing/property-tests' },
            { label: 'Quick Reference for Agents', slug: 'reference/agent-quick-reference' },
            { label: 'API Reference (ExDoc)', link: '/api/' },
          ],
        },
      ],
    }),
  ],
});
