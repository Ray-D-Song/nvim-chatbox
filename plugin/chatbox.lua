if vim.g.loaded_nvim_chatbox then
  return
end
vim.g.loaded_nvim_chatbox = 1

vim.api.nvim_create_user_command("Chatbox", function(cmd_opts)
  local chatbox = require("chatbox")
  if cmd_opts.range > 0 then
    chatbox.open_visual()
  else
    chatbox.open({ prompt = cmd_opts.args ~= "" and cmd_opts.args or nil })
  end
end, {
  range = true,
  nargs = "*",
  desc = "Open nvim-chatbox AI Q&A float (optionally with an initial prompt)",
})

vim.api.nvim_create_user_command("ChatboxToggle", function()
  require("chatbox").toggle()
end, { desc = "Toggle nvim-chatbox floating windows" })

vim.api.nvim_create_user_command("ChatboxClose", function()
  require("chatbox").close()
end, { desc = "Close nvim-chatbox floating windows" })

vim.api.nvim_create_user_command("ChatboxClear", function()
  require("chatbox").clear()
end, { desc = "Clear nvim-chatbox conversation history" })

vim.api.nvim_create_user_command("ChatboxStop", function()
  require("chatbox").cancel()
end, { desc = "Stop active nvim-chatbox AI generation" })

vim.api.nvim_create_user_command("ChatboxSessions", function()
  require("chatbox").sessions()
end, { desc = "Browse and restore persisted nvim-chatbox sessions" })
