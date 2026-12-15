local history = require('redline.source.history')

local function repo(dir, ...)
    local out = vim.system(vim.list_extend({ 'git' }, { ... }), { cwd = dir, text = true }):wait()
    assert(out.code == 0, out.stderr)
    return vim.trim(out.stdout or '')
end

local function wait(cb)
    assert(vim.wait(8000, cb, 10), 'historical operation timed out')
end

describe('historical workspaces', function()
    it('pins a root commit, isolates dirty work, and keeps edits at the historical commit', function()
        local dir = vim.fn.tempname()
        vim.fn.mkdir(dir, 'p')
        repo(dir, 'init', '-b', 'main')
        repo(dir, 'config', 'user.name', 'Redline Test')
        repo(dir, 'config', 'user.email', 'test@example.test')
        vim.fn.writefile({ 'base' }, dir .. '/a.txt')
        repo(dir, 'add', '.')
        repo(dir, 'commit', '-m', 'first')
        local first = repo(dir, 'rev-parse', 'HEAD')
        vim.fn.writefile({ 'second' }, dir .. '/a.txt')
        repo(dir, 'commit', '-am', 'second')
        local top = repo(dir, 'rev-parse', 'HEAD')
        vim.fn.writefile({ 'staged' }, dir .. '/a.txt')
        repo(dir, 'add', 'a.txt')
        local staged = repo(dir, 'diff', '--cached')
        local src, err
        history.create(dir, first:sub(1, 8), nil, function(s, e)
            src, err = s, e
        end)
        wait(function()
            return src or err
        end)
        assert(src, err)
        eq(first, src.head_oid)
        assert(src.workspace.root ~= dir)
        eq(vim.uv.fs_realpath(src.workspace.root), src.workspace.root)
        eq(first, repo(src.workspace.root, 'rev-parse', 'HEAD'))
        local files, loaded, a, b, h
        src.list_files(function(f)
            files = f
        end)
        wait(function()
            return files
        end)
        eq(
            { 'a.txt' },
            vim.tbl_map(function(e)
                return e.path
            end, files)
        )
        src.get_content(files[1], function(l, r, p)
            a, b, h, loaded = l, r, p, true
        end)
        wait(function()
            return loaded
        end)
        eq(nil, a)
        eq({ 'base' }, b)
        eq({ 'base' }, h)
        vim.fn.writefile({ 'review edit' }, src.workspace.root .. '/a.txt')
        eq('', repo(src.workspace.root, 'diff', '--cached'))
        assert(repo(src.workspace.root, 'diff'):find('+review edit', 1, true))
        local patch
        require('redline.patch').build({ root = src.workspace.root, source = src }, nil, function(data)
            patch = data
        end)
        wait(function()
            return patch
        end)
        assert(patch:find('-base', 1, true) and patch:find('+review edit', 1, true))
        local clean = vim.fn.tempname()
        repo(dir, 'worktree', 'add', '--detach', clean, first)
        local applied = vim.system({ 'git', 'apply', '--check', '-' }, { cwd = clean, stdin = patch }):wait()
        eq(0, applied.code)
        eq(0, vim.system({ 'git', 'apply', '-' }, { cwd = clean, stdin = patch }):wait().code)
        eq({ 'review edit' }, vim.fn.readfile(clean .. '/a.txt'))
        repo(dir, 'worktree', 'remove', '--force', clean)
        local again
        history.create(dir, first, nil, function(s)
            again = s
        end)
        wait(function()
            return again
        end)
        eq(src.workspace.root, again.workspace.root)
        local from_linked
        history.create(src.workspace.root, first, nil, function(s, e)
            from_linked, err = s, e
        end)
        wait(function()
            return from_linked or err
        end)
        assert(from_linked, err)
        eq(src.workspace.root, from_linked.workspace.root)
        eq({ 'review edit' }, vim.fn.readfile(again.workspace.root .. '/a.txt'))
        eq(top, repo(dir, 'rev-parse', 'HEAD'))
        eq(staged, repo(dir, 'diff', '--cached'))
        repo(dir, 'worktree', 'remove', '--force', src.workspace.root)
        vim.fn.delete(dir, 'rf')
    end)

    it('uses the checked-out tip only when it is clean, and compares a range directly', function()
        local dir = vim.fn.tempname()
        vim.fn.mkdir(dir, 'p')
        repo(dir, 'init', '-b', 'main')
        repo(dir, 'config', 'user.name', 'Redline Test')
        repo(dir, 'config', 'user.email', 'test@example.test')
        repo(dir, 'commit', '--allow-empty', '-m', 'base')
        local first = repo(dir, 'rev-parse', 'HEAD')
        repo(dir, 'commit', '--allow-empty', '-m', 'tip')
        local top = repo(dir, 'rev-parse', 'HEAD')
        local src, err
        history.create(dir, first, top, function(s, e)
            src, err = s, e
        end)
        wait(function()
            return src or err
        end)
        assert(src, err)
        eq(false, src.workspace.managed)
        eq(first, src.base_oid)
        eq(top, src.head_oid)
        vim.fn.delete(dir, 'rf')
    end)

    it('parses NUL-delimited renamed paths with embedded whitespace', function()
        local parse = require('redline.source').parse_files
        local files = parse('R100\0old\tfile\0new\nfile\0', '2\t1\t\0old\tfile\0new\nfile\0', '')
        eq({
            {
                path = 'new\nfile',
                old_path = 'old\tfile',
                status = 'R',
                additions = 2,
                deletions = 1,
                binary = false,
            },
        }, files)
    end)
end)
