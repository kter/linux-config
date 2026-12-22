return {
  "benlubas/molten-nvim",
  lazy = false, -- a remote plugin: Python only starts when a kernel is started
  init = function()
    local ipynb = require("config.ipynb")
    ipynb.setup()
    vim.g.python3_host_prog = ipynb.host_venv .. "/bin/python"
    vim.g.molten_virt_text_output = true
    vim.g.molten_virt_text_max_lines = 20
    vim.g.molten_wrap_output = true
    vim.g.molten_auto_open_output = false
  end,
  build = { function()
    local venv = require("config.ipynb").host_venv
    local python = venv .. "/bin/python"
    local function run(cmd)
      local result = vim.system(cmd):wait()
      if result.code ~= 0 then error(result.stderr) end
    end
    if vim.fn.executable(python) == 0 then
      run({ "uv", "venv", "--python", "3.12", venv })
    end
    run({ "uv", "pip", "install", "--python", python, "pynvim", "jupyter_client", "nbformat", "pillow" })
    -- Molten writes connection files here but never creates the directory.
    run({ python, "-c", "import os, jupyter_core.paths as p; os.makedirs(p.jupyter_runtime_dir(), 0o700, True)" })
  end, ":UpdateRemotePlugins" },
}
