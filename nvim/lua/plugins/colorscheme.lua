return {
  -- Monokai Soda, the closest Neovim match for Ghostty's theme
  {
    "tanvirtin/monokai.nvim",
    priority = 1000,
    -- The theme's selection is nearly the background's grey; this is VSCode's blue.
    init = function()
      vim.api.nvim_create_autocmd("ColorScheme", {
        pattern = "monokai_soda",
        callback = function()
          vim.api.nvim_set_hl(0, "Visual", { bg = "#264f78" })
        end,
      })
    end,
  },

  -- Configure LazyVim to load it (colors/monokai_soda.vim applies the Soda palette)
  {
    "LazyVim/LazyVim",
    opts = {
      colorscheme = "monokai_soda",
    },
  },
}
