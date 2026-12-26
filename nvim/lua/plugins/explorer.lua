-- Explorer filter: Enter (or l) on a file opens it and keeps the filter, so the next match is one
-- key away; stock Enter clears the filter and reveals the file. Directories keep the stock
-- behaviour. Esc clears an active filter, otherwise closes the explorer as before. The keys get
-- their own action because the explorer's setup merges its `confirm` over ours.
return {
  "folke/snacks.nvim",
  opts = {
    picker = {
      sources = {
        explorer = {
          actions = {
            explorer_open_keep = function(picker, item, action)
              if item and not item.dir and picker.input.filter.meta.searching then
                return Snacks.picker.actions.jump(picker, item, action)
              end
              return picker:action("confirm")
            end,
            explorer_esc = function(picker)
              if picker.input.filter.meta.searching then
                return picker.input:set("", "")
              end
              return picker:action("cancel")
            end,
          },
          win = {
            input = {
              keys = {
                ["<CR>"] = { "explorer_open_keep", mode = { "n", "i" } },
                ["<Esc>"] = "explorer_esc",
              },
            },
            list = {
              keys = {
                ["<CR>"] = "explorer_open_keep",
                ["l"] = "explorer_open_keep",
                ["<Esc>"] = "explorer_esc",
              },
            },
          },
        },
      },
    },
  },
}
