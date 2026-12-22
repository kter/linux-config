-- Edit .ipynb files as "# %%" Python text and run cells through molten-nvim.
-- scripts/ipynb_buffer.py does the conversion and explains the format.
local M = {}

local script = vim.fn.stdpath("config") .. "/scripts/ipynb_buffer.py"
M.host_venv = vim.fn.stdpath("data") .. "/python-venv"

local function convert(args, stdin)
  local cmd = vim.list_extend({ "python3", "-I", script }, args)
  local result = vim.system(cmd, { stdin = stdin }):wait()
  return result.code == 0, result.code == 0 and result.stdout or result.stderr
end

local function fail(message)
  vim.notify("ipynb: " .. vim.trim(message), vim.log.levels.ERROR)
end

local function mtime(path)
  local stat = vim.uv.fs_stat(path)
  return stat and (stat.mtime.sec .. "." .. stat.mtime.nsec) or ""
end

-- Cells as { first, last, kind }: 1-based lines of the body, marker excluded.
local function get_cells(buf)
  local cells = {}
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for i, line in ipairs(lines) do
    local kind = line:match("^# %%%%%s*$") and "code" or line:match("^# %%%% %[(%a+)%]%s*$")
    if kind then
      if #cells > 0 then cells[#cells].last = i - 1 end
      cells[#cells + 1] = { first = i + 1, last = #lines, kind = kind }
    end
  end
  for _, cell in ipairs(cells) do
    while cell.last >= cell.first and vim.trim(lines[cell.last]) == "" do
      cell.last = cell.last - 1
    end
  end
  return cells
end

local function current_cell(cells)
  local row, index = vim.fn.line("."), nil
  for i, cell in ipairs(cells) do
    if cell.first - 1 <= row then index = i end
  end
  return index
end

local function jump(step)
  local cells = get_cells(0)
  local cell = cells[(current_cell(cells) or 0) + step]
  if cell then
    vim.api.nvim_win_set_cursor(0, { math.min(cell.first, vim.fn.line("$")), 0 })
  end
end

-- Molten drops the output of code sent before the kernel is ready, and shows
-- later outputs under the wrong cells. Hold cells back until it is.
local ready = {} ---@type table<string, boolean?>
local held = {} ---@type table<string, { buf: integer, cells: table[] }?>

local function kernel()
  return vim.fn.MoltenRunningKernels(true)[1]
end

-- Run the kernel in the notebook's directory with the packages of the uv
-- project around it. ipykernel is layered on top, so the project is untouched.
local function start_kernel()
  if kernel() then return true end
  local path = vim.fn.resolve(vim.api.nvim_buf_get_name(0))
  local dir = vim.fs.dirname(path)
  -- One name per notebook, because Molten uses it as the id of the kernel.
  local label = vim.fn.fnamemodify(path, ":t:r"):gsub("[^%w._-]", "-")
  local name = ("%s-%s"):format(label, vim.fn.sha256(path):sub(1, 8)):lower()
  local spec_dir = M.host_venv .. "/share/jupyter/kernels/" .. name
  local spec, tmp = spec_dir .. "/kernel.json", ("%s/%d.tmp"):format(spec_dir, vim.fn.getpid())
  vim.fn.mkdir(spec_dir, "p")
  vim.fn.writefile({
    vim.json.encode({
      argv = {
        "uv", "run", "--directory", dir, "--no-sync", "--with", "ipykernel",
        "python", "-m", "ipykernel_launcher", "-f", "{connection_file}",
      },
      display_name = name,
      language = "python",
    }),
  }, tmp)
  vim.uv.fs_rename(tmp, spec) -- atomic: another Neovim may be reading it
  ready[name], held[name] = nil, nil
  vim.cmd.MoltenInit(name)
  return kernel() ~= nil
end

local function evaluate(cells)
  for _, cell in ipairs(cells) do
    if cell.kind == "code" and cell.last >= cell.first then
      vim.fn.MoltenEvaluateRange(cell.first, cell.last)
    end
  end
end

local function run(cells)
  if not start_kernel() then return end
  local id = kernel()
  if ready[id] then return evaluate(cells) end
  held[id] = held[id] or { buf = vim.api.nvim_get_current_buf(), cells = {} }
  vim.list_extend(held[id].cells, cells)
end

local function on_kernel_ready(event)
  local id = event.data.kernel_id
  local queue = held[id]
  ready[id], held[id] = true, nil
  if not queue then return end
  vim.schedule(function()
    if vim.api.nvim_buf_is_valid(queue.buf) then
      vim.api.nvim_buf_call(queue.buf, function() evaluate(queue.cells) end)
    end
  end)
end

local function restart()
  local id = kernel()
  if not id then return end
  ready[id], held[id] = nil, nil
  vim.cmd("MoltenRestart!")
end

local function run_current()
  local cells = get_cells(0)
  run({ cells[current_cell(cells)] })
end

local function transfer_outputs(command)
  if not start_kernel() then return end
  local path = vim.fn.fnameescape(vim.api.nvim_buf_get_name(0))
  vim.cmd(("%s %s %s"):format(command, path, kernel()))
end

local function save_with_outputs()
  vim.cmd.write()
  if vim.bo.modified then return end
  transfer_outputs("MoltenExportOutput!")
  vim.b.ipynb_mtime = mtime(vim.api.nvim_buf_get_name(0))
end

local function set_keymaps(buf)
  local function map(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, desc = "Notebook: " .. desc })
  end
  map("<leader>jj", run_current, "run cell")
  map("<leader>jn", function() run_current() jump(1) end, "run cell and go to next")
  map("<leader>ja", function() run(get_cells(0)) end, "run all cells")
  map("<leader>jo", "<cmd>noautocmd MoltenEnterOutput<cr>", "open output")
  map("<leader>jp", "<cmd>MoltenImagePopup<cr>", "open image output")
  map("<leader>jx", "<cmd>MoltenInterrupt<cr>", "interrupt kernel")
  map("<leader>jR", restart, "restart kernel and clear outputs")
  map("<leader>jl", function() transfer_outputs("MoltenImportOutput") end, "load saved outputs")
  map("<leader>jw", save_with_outputs, "save with outputs")
  map("]j", function() jump(1) end, "next cell")
  map("[j", function() jump(-1) end, "previous cell")
end

local function read(event)
  local buf, path = event.buf, event.match
  local text = "# %%\n"
  if vim.fn.getfsize(path) > 0 then
    local ok, output = convert({ "read", path })
    if not ok then
      -- Leave nothing editable behind: saving it would destroy the notebook.
      vim.bo[buf].modifiable = false
      return fail(output)
    end
    text = output
  end

  vim.bo[buf].modifiable = true
  local undolevels = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1 -- the initial load is not an undo step
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
  vim.bo[buf].undolevels = undolevels
  vim.bo[buf].modified = false
  vim.bo[buf].swapfile = false
  vim.b[buf].ipynb_mtime = mtime(path)
  vim.bo[buf].filetype = "python"
  set_keymaps(buf)
end

local function write(event)
  local buf, target = event.buf, event.match
  local path = vim.api.nvim_buf_get_name(buf)
  if not vim.bo[buf].modifiable then
    return fail("not saved: the notebook was not loaded")
  end
  local same = target == path
  if same and vim.v.cmdbang == 0 and mtime(path) ~= vim.b[buf].ipynb_mtime then
    return fail("not saved: the file changed on disk (:e! to reload, :w! to overwrite)")
  end
  if not same and vim.v.cmdbang == 0 and vim.uv.fs_stat(target) then
    return fail("not saved: " .. target .. " exists (add ! to overwrite)")
  end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ok, output = convert({ "write", path, target }, table.concat(lines, "\n"))
  if not ok then return fail("not saved: " .. output) end
  if same then
    vim.b[buf].ipynb_mtime = mtime(path)
    vim.bo[buf].modified = false
  end
  vim.api.nvim_echo({ { ('"%s" written'):format(vim.fn.fnamemodify(target, ":~:.")) } }, false, {})
end

function M.setup()
  local group = vim.api.nvim_create_augroup("user-ipynb", { clear = true })
  local function on(event, callback)
    vim.api.nvim_create_autocmd(event, { group = group, pattern = "*.ipynb", callback = callback })
  end
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "MoltenKernelReady",
    callback = on_kernel_ready,
  })
  on("BufReadCmd", read)
  on("BufWriteCmd", write)
  on({ "FileWriteCmd", "FileAppendCmd" }, function()
    fail("not saved: a notebook can only be written as a whole")
  end)
end

return M
