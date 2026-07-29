describe("commit deployment", function()
  local transfer = require("transfer")
  local commit = require("transfer.commit")

  -- own project dir, the deployment config lives in the cwd
  local origin = vim.loop.cwd()
  local project = vim.fn.tempname()
  vim.fn.mkdir(project, "p")
  vim.cmd("cd " .. vim.fn.fnameescape(project))

  -- plenary's busted has no teardown, so every test runs from the project dir
  -- and the last one puts the cwd back
  before_each(function()
    vim.cmd("cd " .. vim.fn.fnameescape(project))
  end)

  it("parses diff-tree output", function()
    local changes = commit.parse_name_status({
      "A\tdomain/test/new.php",
      "M\tdomain/test/index.php",
      "D\tdomain/test/old.php",
      "R096\tdomain/test/from.php\tdomain/test/to.php",
      "",
    })

    assert.equals(4, #changes)
    assert.same({ status = "A", path = "domain/test/new.php" }, changes[1])
    assert.same({ status = "M", path = "domain/test/index.php" }, changes[2])
    assert.same({ status = "D", path = "domain/test/old.php" }, changes[3])
    assert.same({ status = "R", path = "domain/test/to.php", old_path = "domain/test/from.php" }, changes[4])

    assert.same({
      "domain/test/new.php",
      "domain/test/index.php",
      "domain/test/old.php",
      "domain/test/to.php",
      "domain/test/from.php",
    }, commit.changed_paths(changes))
  end)

  -- git C-quotes paths holding non ASCII bytes, quotes, backslashes or control
  -- characters, and leaves everything else, spaces included, alone
  it("parses paths git quotes", function()
    local changes = commit.parse_name_status({
      "A\tlive/with space.php",
      'A\t"live/\\303\\274n\\303\\257code.php"',
      'M\t"live/quote\\"name.php"',
      'D\t"live/new\\nline.php"',
      'R100\t"live/back\\\\slash.php"\tlive/plain.php',
    })

    assert.equals(5, #changes)
    assert.same({ status = "A", path = "live/with space.php" }, changes[1])
    assert.same({ status = "A", path = "live/ünïcode.php" }, changes[2])
    assert.same({ status = "M", path = 'live/quote"name.php' }, changes[3])
    -- a newline in a name must not truncate the path to "live/new"
    assert.same({ status = "D", path = "live/new\nline.php" }, changes[4])
    assert.same({ status = "R", path = "live/plain.php", old_path = "live/back\\slash.php" }, changes[5])
  end)

  it("leaves unquoted paths untouched", function()
    assert.equals("live/index.php", commit.unquote_path("live/index.php"))
    assert.equals("live/with space.php", commit.unquote_path("live/with space.php"))
  end)

  it("plans remote actions", function()
    transfer.setup({
      config_template = [[
return {
  ["server4"] = {
    host = "server4",
    mappings = {
      {
        ["local"] = "domain/test",
        ["remote"] = "/var/www",
      },
    },
    excludedPaths = {
      "domain/test/.env",
    },
  },
}
]],
    })
    vim.cmd("TransferInit")
    local root = vim.loop.cwd()

    local actions, unmapped, excluded = commit.plan({
      { status = "A", path = "domain/test/new.php" },
      { status = "M", path = "domain/test/index.php" },
      { status = "D", path = "domain/test/old.php" },
      { status = "R", path = "domain/test/to.php", old_path = "domain/test/from.php" },
      { status = "M", path = "domain/test/.env" },
      { status = "M", path = "outside/of/mappings.php" },
    }, root)

    assert.same({ "outside/of/mappings.php" }, unmapped)
    assert.same({ "domain/test/.env" }, excluded)

    assert.equals(5, #actions)
    assert.same({ "upload", "upload", "delete", "upload", "delete" }, vim.tbl_map(function(a)
      return a.kind
    end, actions))
    assert.equals("scp://server4//var/www/new.php", actions[1].remote)
    assert.equals("scp://server4//var/www/old.php", actions[3].remote)
    -- rename uploads the new path and deletes the old one
    assert.equals("domain/test/to.php", actions[4].rel)
    assert.equals("domain/test/from.php", actions[5].rel)
  end)

  -- deleting the old path of a rename would remove the file just uploaded
  -- when both resolve to the same remote path
  it("keeps a rename from deleting its own upload", function()
    transfer.setup({
      config_template = [[
return {
  ["server5"] = {
    host = "server5",
    mappings = {
      { ["local"] = "live", ["remote"] = "/var/www" },
      { ["local"] = "legacy", ["remote"] = "/var/www" },
    },
  },
}
]],
    })
    vim.fn.delete(".nvim/deployment.lua")
    vim.cmd("TransferInit")
    local root = vim.loop.cwd()

    local actions = commit.plan({
      { status = "R", path = "live/index.php", old_path = "legacy/index.php" },
    }, root)

    assert.equals(1, #actions)
    assert.equals("upload", actions[1].kind)
    assert.equals("scp://server5//var/www/index.php", actions[1].remote)

    vim.fn.delete(".nvim/deployment.lua")
  end)

  it("builds quickfix items", function()
    local actions = {
      { kind = "upload", path = "/p/live/a.php", rel = "live/a.php", remote = "scp://h//var/www/a.php" },
      { kind = "delete", path = "/p/live/b.php", rel = "live/b.php", remote = "scp://h//var/www/b.php" },
    }
    local items = commit.qf_items(actions, { "live/.env" }, "/p")

    assert.equals(3, #items)
    assert.same({ filename = "/p/live/a.php", lnum = 1, text = "upload  ->  scp://h//var/www/a.php" }, items[1])
    assert.same({ filename = "/p/live/b.php", lnum = 1, text = "delete  ->  scp://h//var/www/b.php" }, items[2])
    assert.same({ filename = "/p/live/.env", lnum = 1, text = "skip  (excluded from deployment)" }, items[3])
  end)

  it("splits scp paths", function()
    local host, file = transfer.split_scp_path("scp://web@server4//var/www/index.php")
    assert.equals("web@server4", host)
    assert.equals("/var/www/index.php", file)
  end)

  -- the config and its mappings are read from the cwd, so a file above it
  -- has no mapping even though git reports it as part of the commit
  it("refuses files above the cwd", function()
    transfer.setup({
      config_template = [[
return {
  ["server7"] = {
    host = "server7",
    mappings = { { ["local"] = "", ["remote"] = "/var/www" } },
  },
}
]],
    })
    vim.fn.delete(".nvim/deployment.lua")
    vim.cmd("TransferInit")

    -- pretend the git root sits one level above the cwd
    local cwd = vim.loop.cwd()
    local root = vim.fn.fnamemodify(cwd, ":h")
    local inside = vim.fn.fnamemodify(cwd, ":t") .. "/index.php"

    local actions, unmapped = commit.plan({
      { status = "M", path = inside },
      { status = "M", path = "above.php" },
    }, root)

    assert.same({ "above.php" }, unmapped)
    assert.equals(1, #actions)
    assert.equals("scp://server7//var/www/index.php", actions[1].remote)

    vim.fn.delete(".nvim/deployment.lua")
  end)

  it("collects the remote directories uploads need", function()
    local deployment = { host = "server6", username = "web" }
    local groups = commit.remote_dirs({
      { kind = "upload", remote = "scp://web@server6//var/www/a.php", deployment = deployment },
      { kind = "upload", remote = "scp://web@server6//var/www/b.php", deployment = deployment },
      { kind = "upload", remote = "scp://web@server6//var/www/new/c.php", deployment = deployment },
      -- deletes need no directory, and a file in the home dir has no parent
      { kind = "delete", remote = "scp://web@server6//var/www/gone/d.php", deployment = deployment },
      { kind = "upload", remote = "scp://web@server6/home.php", deployment = deployment },
    })

    assert.equals(1, #groups)
    assert.equals("web@server6", groups[1].key)
    assert.same({ "/var/www", "/var/www/new" }, groups[1].dirs)
  end)

  it("groups remote directories per deployment", function()
    local one = { host = "server6", username = "web" }
    local two = { host = "server7" }
    local groups = commit.remote_dirs({
      { kind = "upload", remote = "scp://web@server6//var/www/a.php", deployment = one },
      { kind = "upload", remote = "scp://server7/rel/dir/b.php", deployment = two },
      { kind = "upload", remote = "scp://web@server6//var/www/c.php", deployment = one },
      -- a file at the remote filesystem root has no directory to create
      { kind = "upload", remote = "scp://server7//d.php", deployment = two },
    })

    assert.equals(2, #groups)
    assert.equals("web@server6", groups[1].key)
    assert.same({ "/var/www" }, groups[1].dirs)
    assert.equals("@server7", groups[2].key)
    assert.same({ "rel/dir" }, groups[2].dirs)
  end)

  it("keys passwords per user and host", function()
    assert.equals("@server4", commit.deployment_key({ host = "server4" }))
    assert.equals("deploy@server4", commit.deployment_key({ host = "server4", username = "deploy" }))
    assert.not_equals(
      commit.deployment_key({ host = "server4", username = "deploy" }),
      commit.deployment_key({ host = "server4", username = "root" })
    )
  end)

  it("restores the previous directory", function()
    vim.cmd("cd " .. vim.fn.fnameescape(origin))
    vim.fn.delete(project, "rf")
    assert.equals(origin, vim.loop.cwd())
  end)
end)
