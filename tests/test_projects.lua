local config = require('redline.config')
local projects = require('redline.projects')

local function git(cwd, ...)
    local result = vim.system(vim.list_extend({ 'git' }, { ... }), { cwd = cwd }):wait()
    assert(result.code == 0, result.stderr)
end

local function checkout(path, remote)
    vim.fn.mkdir(path, 'p')
    git(path, 'init', '-q')
    git(path, 'remote', 'add', 'origin', remote)
end

local function fixture(test)
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, 'p')
    dir = assert(vim.uv.fs_realpath(dir))
    local root = dir .. '/projects'
    vim.fn.mkdir(root, 'p')
    local ok, err = xpcall(function()
        config.setup({ projects_root = root })
        test(root, dir)
    end, debug.traceback)
    config.setup({})
    vim.fn.delete(dir, 'rf')
    assert(ok, err)
end

local function resolve(fn, ...)
    local args = { ... }
    local result
    args[#args + 1] = function(path, extra)
        result = { path, extra }
    end
    fn(unpack(args))
    local completed = vim.wait(3000, function()
        return result ~= nil
    end)
    assert(completed, 'project lookup timed out')
    return result[1], result[2]
end

describe('project checkout lookup', function()
    it('resolves a named checkout from the root and from a nested directory', function()
        fixture(function(root)
            local data = root .. '/data checkout'
            checkout(data, 'https://github.com/Example-Org/data.git')
            local subdir = root .. '/backend/src/lib'
            vim.fn.mkdir(subdir, 'p')
            eq(data, resolve(projects.named, root, 'data checkout'))
            eq(data, resolve(projects.named, subdir, 'data checkout'))
        end)
    end)

    it('requires a checkout within the configured projects root', function()
        fixture(function(root)
            local outside = root .. '-other'
            checkout(outside, 'https://github.com/Example-Org/data.git')
            assert(vim.uv.fs_symlink(outside, root .. '/escaped', { dir = true }))
            checkout(root, 'https://github.com/Example-Org/main-service.git')
            vim.fn.mkdir(root .. '/not-a-checkout', 'p')
            local function rejected(cwd, name, reason)
                local path, err = resolve(projects.named, cwd, name)
                eq(nil, path)
                assert(err and err:find(reason, 1, true), err)
            end
            rejected(outside, 'not-a-checkout', 'outside projects_root')
            rejected(root, '../projects-other', 'Expected a project directory name')
            rejected(root, 'escaped', 'not a directory within projects_root')
            rejected(root, 'missing', 'not a directory within projects_root')
            rejected(root, 'not-a-checkout', 'not a Git checkout')
            config.setup({})
            rejected(root, 'data', 'Set projects_root')
        end)
    end)

    it('prefers an alias with a matching remote and falls back to the same-named checkout', function()
        fixture(function(root)
            local alias, direct = root .. '/backend', root .. '/main-service'
            local pr = { host = 'github.com', owner = 'EXAMPLE-ORG', repo = 'main-service' }
            checkout(alias, 'git@github.com:Example-Org/main-service.git')
            checkout(direct, 'https://github.com/Example-Org/main-service.git')
            config.setup({ projects_root = root, repo_aliases = { ['Example-Org/main-service'] = 'backend' } })
            eq({ alias, 'origin' }, { resolve(projects.for_url, root, pr) })
            git(alias, 'remote', 'set-url', 'origin', 'https://github.com/someone-else/main-service.git')
            eq({ direct, 'origin' }, { resolve(projects.for_url, root, pr) })
        end)
    end)

    it('uses the matching current checkout as a fallback, but does not search unrelated siblings', function()
        fixture(function(root)
            local current = root .. '/nonstandard'
            local pr = { host = 'github.com', owner = 'Example-Org', repo = 'data' }
            checkout(current, 'ssh://git@github.com/Example-Org/data.git')
            checkout(root .. '/data', 'https://github.com/someone-else/data.git')
            eq(nil, resolve(projects.for_url, root, pr))
            eq({ current, 'origin' }, { resolve(projects.for_url, current, pr) })
            config.setup({})
            eq({ current, 'origin' }, { resolve(projects.for_url, current, pr) })
        end)
    end)
end)
