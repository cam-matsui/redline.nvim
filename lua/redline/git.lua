---Async git plumbing. Every function takes a callback invoked on the main
---loop (vim.schedule), so callers may touch buffers/windows freely.

local M = {}

function M.raw(args, opts, cb)
    local cmd = vim.list_extend({ 'git' }, args)
    local ok, handle = pcall(
        vim.system,
        cmd,
        { cwd = opts.cwd, stdin = opts.stdin, timeout = opts.timeout or 60000 },
        function(out)
            vim.schedule(function()
                cb(out)
            end)
        end
    )
    if not ok then
        vim.schedule(function()
            cb({ code = -1, stdout = '', stderr = tostring(handle) })
        end)
        return
    end
    return handle
end

function M.resolve(root, ref, cb)
    M.run(
        { 'rev-parse', '--verify', '--end-of-options', ref .. '^{commit}' },
        { cwd = root, silent = true },
        function(lines)
            cb(lines and lines[1])
        end
    )
end

function M.empty_tree(root, cb)
    M.raw({ 'hash-object', '-t', 'tree', '--stdin' }, { cwd = root, stdin = '' }, function(out)
        cb(out.code == 0 and vim.trim(out.stdout) or nil)
    end)
end

---Run `git <args>` in `cwd` and call `cb(stdout_lines|nil)`.
---Non-zero exit calls `cb(nil)`; unless `opts.silent`, the git error is shown
---via vim.notify. Expected failures (e.g. `git show` on a file that does not
---exist at a revision) should pass `silent = true`.
---@param args string[]
---@param opts { cwd?: string, silent?: boolean }
---@param cb fun(lines: string[]|nil)
function M.run(args, opts, cb)
    return M.raw(args, opts, function(out)
        if out.code ~= 0 then
            if not opts.silent then
                vim.notify(
                    ('redline: git %s failed:\n%s'):format(table.concat(args, ' '), out.stderr or ''),
                    vim.log.levels.ERROR
                )
            end
            cb(nil)
            return
        end
        local lines = vim.split((out.stdout or ''):gsub('\r\n', '\n'), '\n', { plain = true })
        if lines[#lines] == '' then
            table.remove(lines)
        end
        cb(lines)
    end)
end

---Repo root for cwd. `silent` suppresses the "not a repository" error
---for callers that treat that as a normal case.
---@param cb fun(root: string|nil)
---@param silent? boolean
---@param cwd? string
function M.root(cb, silent, cwd)
    M.run({ 'rev-parse', '--show-toplevel' }, { silent = silent, cwd = cwd }, function(lines)
        cb(lines and lines[1] or nil)
    end)
end

---File contents at a revision, e.g. show('HEAD', 'lua/foo.lua', root, cb).
---cb(nil) when the file does not exist at that revision.
---@param rev string
---@param path string
---@param root string
---@param cb fun(lines: string[]|nil)
function M.show(rev, path, root, cb)
    M.run({ 'show', rev .. ':' .. path }, { cwd = root, silent = true }, cb)
end

return M
