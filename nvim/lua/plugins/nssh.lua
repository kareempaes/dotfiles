-- On a server opened with nssh: leave out the language tools that need a program the server lacks, which would
-- otherwise fail with a message at every start. Once the program is there, the next start installs them.
if vim.env.NVIM_APPNAME ~= "nssh" then
  return {}
end

-- LazyVim's Svelte extra warns that its tool is missing
local get_pkg_path = LazyVim.get_pkg_path
function LazyVim.get_pkg_path(pkg, path)
  return get_pkg_path(pkg, path, { warn = false })
end

local needs = { npm = "npm", golang = "go", pypi = "python3" }

return {
  {
    "mason-org/mason.nvim",
    opts = function()
      local Package = require("mason-core.package")
      local is_installed = Package.is_installed
      -- what LazyVim and mason-lspconfig both ask before they install
      function Package:is_installed(...)
        local need = needs[self.spec.source.id:match("^pkg:(%w+)/")]
        -- golangci-lint is a plain download, but runs `go`
        need = self.name == "golangci-lint" and "go" or need
        return need ~= nil and vim.fn.executable(need) == 0 or is_installed(self, ...)
      end
    end,
  },
  {
    "mfussenegger/nvim-lint",
    opts = function()
      local lint = require("lint")
      local try_lint = lint.try_lint
      function lint.try_lint(names)
        try_lint(names, {
          filter = function(linter)
            local cmd = type(linter.cmd) == "function" and linter.cmd() or linter.cmd
            return vim.fn.executable(cmd) == 1
          end,
        })
      end
    end,
  },
}
