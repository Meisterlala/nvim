return {
  cmd = { 'bend2-lsp', '--stdio' },
  filetypes = { 'bend2' },
  root_markers = { '.git' },
  capabilities = require('cmp_nvim_lsp').default_capabilities(),
}
