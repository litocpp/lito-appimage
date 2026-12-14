local lito = require("@lito")
local elf = require("@lito.elf")
local appimage = {}

local system_libraries = {
  "libc.so.*", "libdl.so.*", "libm.so.*", "libpthread.so.*", "librt.so.*", "libresolv.so.*",
  "libgcc_s.so.*", "libstdc++.so.*", "libz.so.*", "libexpat.so.*", "libfontconfig.so.*",
  "libfreetype.so.*", "libharfbuzz.so.*", "libdrm.so.*", "libgbm.so.*", "libwayland-client.so.*",
  "libGL.so.*", "libEGL.so.*", "libGLX.so.*", "libGLdispatch.so.*", "libX11.so.*", "libxcb.so.*",
}

local function path(root, value)
  return value:sub(1, 1) == "/" and value or root .. "/" .. value
end

local function basename(file)
  return assert(file:match("([^/]+)$"), "invalid filename " .. file)
end

local function run(tool, args, cwd)
  lito.run { tool = tool, args = args, cwd = cwd }
end

local function install(source, dest, mode)
  local kind = lito.file_kind(dest)
  assert(not kind or kind == "file", "unsafe install destination " .. dest)
  run("install", { "-m" .. mode, "-T", "--", source, dest })
end

local function cached_tool(cache, repo, file)
  local dest = cache .. "/" .. file
  local kind = lito.file_kind(dest)
  if kind ~= "file" and kind ~= "symlink" then
    lito.mkdir(cache)
    local tmp = lito.temp_dir(cache) .. "/" .. file
    local url = "https://github.com/" .. repo .. "/releases/download/continuous/" .. file
    run("curl", { "-fsSL", "--retry", "3", "-o", tmp, url })
    run("chmod", { "+x", tmp })
    lito.link_file(tmp, dest)
  end
  return dest
end

local function exclusions(extra)
  local patterns = {}
  for _, globs in ipairs({ system_libraries, extra or {} }) do
    for _, glob in ipairs(globs) do
      local pattern = glob:gsub("%p", function(c)
        if c == "*" then return ".*" end
        if c == "?" then return "." end
        return "%" .. c
      end)
      table.insert(patterns, "^" .. pattern .. "$")
    end
  end
  return function(name)
    for _, pattern in ipairs(patterns) do
      if name:match(pattern) then return true end
    end
    return false
  end
end

local function scan(dir, visit)
  for _, name in ipairs(lito.list_dir(dir)) do
    local file = dir .. "/" .. name
    local kind = lito.file_kind(file)
    if kind == "directory" then
      scan(file, visit)
    elseif kind == "file" then
      visit(file, name, dir)
    end
  end
end

local function runpath(usr, dir)
  if dir == usr .. "/lib" then return { "$ORIGIN" } end
  if dir == usr .. "/bin" then return { "$ORIGIN/../lib" } end
  local _, depth = dir:sub(#usr + 1):gsub("/", "")
  return { "$ORIGIN" .. string.rep("/..", depth) .. "/lib", "$ORIGIN" }
end

local function library_name(name)
  assert(name ~= "" and name ~= "." and name ~= ".." and not name:find("/", 1, true),
    "non-relocatable library name " .. name)
  return name
end

local function split_debug(input, usr, symbols)
  local dir = symbols .. "/usr" .. input.dir:sub(#usr + 1) .. "/.debug"
  lito.mkdir(dir)
  local file = dir .. "/" .. basename(input.file) .. ".debug"
  run("llvm-objcopy", { "--only-keep-debug", input.file, file })
  run("llvm-objcopy", { "--strip-unneeded", "--add-gnu-debuglink=" .. file, input.file })
end

local function deploy(options, ctx, usr, arch, symbols)
  local lib = usr .. "/lib"
  local paths = { lib }
  for _, dir in ipairs(options.library_paths or {}) do
    table.insert(paths, path(ctx.package_root, dir))
  end

  local explicit = {}
  for _, source in ipairs(options.libraries or {}) do
    local file = path(ctx.package_root, source)
    local info = elf.inspect(file)
    assert(info and info.dynamic and info.arch == arch, "invalid shared library " .. file)
    local name = library_name(info.soname or basename(file))
    assert(not explicit[name] or explicit[name].canonical_path == info.canonical_path,
      "conflicting explicit library " .. name)
    if not explicit[name] then
      install(info.canonical_path, lib .. "/" .. name, "755")
      explicit[name] = info
    end
  end

  local inputs, staged, sources, debug_inputs = {}, {}, {}, {}
  scan(usr, function(file, name, dir)
    local external = dir == lib and explicit[name]
    local info = external or elf.inspect(file)
    if not info or not (info.dynamic or symbols) then return end
    assert(info.arch == arch, "incorrect ELF architecture in " .. file)
    local input = { file = file, dir = dir, debug = symbols and not external }
    if input.debug then table.insert(debug_inputs, input) end
    if not info.dynamic then return end
    table.insert(inputs, input)
    if dir == lib then
      sources[name] = info.canonical_path
      staged[info.canonical_path] = name
    end
  end)

  -- Resolve the complete input set before copied libraries can change loader search results.
  local excluded = exclusions(options.exclude_libraries)
  local pending = {}
  for _, input in ipairs(inputs) do
    for _, dep in ipairs(elf.dependencies(input.file, { library_paths = paths })) do
      local name = library_name(dep.name)
      if not explicit[name] and not excluded(name) then
        local previous = sources[name]
        if previous then
          assert(previous == dep.canonical_path,
            "conflicting library " .. name .. " from " .. previous .. " and " .. dep.canonical_path)
        else
          local kind = lito.file_kind(lib .. "/" .. name)
          assert(not kind or (kind == "symlink" and staged[dep.canonical_path]),
            "unsafe library destination " .. name)
          table.insert(pending, name)
          sources[name] = dep.canonical_path
        end
      end
    end
  end

  for _, name in ipairs(pending) do
    local source = sources[name]
    local dest = lib .. "/" .. name
    local alias = staged[source]
    if alias then
      run("ln", { "-sfT", "--", alias, dest })
    else
      install(source, dest, "755")
      table.insert(inputs, { file = dest, dir = lib })
      staged[source] = name
    end
  end

  for _, input in ipairs(debug_inputs) do
    split_debug(input, usr, symbols)
  end
  if options.strip_libraries then
    local args = { "--strip-unneeded" }
    for _, input in ipairs(inputs) do
      if input.dir == lib and not input.debug then table.insert(args, input.file) end
    end
    if #args > 1 then run("strip", args) end
  end
  for _, input in ipairs(inputs) do
    elf.set_runpath(input.file, runpath(usr, input.dir))
  end
end

local function root_asset(appdir, asset)
  local dest = appdir .. "/" .. basename(asset)
  if asset:sub(1, 1) == "/" then
    install(asset, dest, "644")
  else
    assert(not ("/" .. asset .. "/"):find("/../", 1, true), "asset outside prefix " .. asset)
    local source = "usr/" .. asset
    assert(lito.file_kind(appdir .. "/" .. source) == "file", "missing AppDir asset " .. asset)
    run("ln", { "-s", "--", source, dest })
  end
  return dest
end

local function build(options, ctx)
  local arch = assert(ctx.target:match("^([%w_]+)%-.*linux"), "AppImage requires a Linux target")
  local pack = options.appimagetool or "appimagetool"
  local runtime = options.runtime_file
  if options.tools_dir then
    local cache = path(ctx.package_root, options.tools_dir)
    local suffix = "-" .. arch .. ".AppImage"
    pack = options.appimagetool or cached_tool(cache, "AppImage/appimagetool", "appimagetool" .. suffix)
    runtime = runtime or cached_tool(cache, "AppImage/type2-runtime", "runtime-" .. arch)
  end

  local appdir = ctx.install_root or ctx.work_dir .. "/AppDir"
  local usr = ctx.install_prefix or appdir .. "/usr"
  if not ctx.install_root then
    lito.mkdir(usr)
    if options.prefix then
      run("cp", { "-a", path(ctx.package_root, options.prefix) .. "/.", usr })
    end
  end
  for _, dir in ipairs({ usr .. "/bin", usr .. "/lib" }) do
    if not lito.file_kind(dir) then lito.mkdir(dir) end
    assert(lito.file_kind(dir) == "directory", "expected directory " .. dir)
  end
  local executable
  if options.binary then
    local binary = ctx.artifacts[options.binary]
    executable = "usr/bin/" .. basename(binary)
    install(binary, appdir .. "/" .. executable, "755")
  end
  for _, source in ipairs(options.binaries or {}) do
    local dest = usr .. "/bin/" .. basename(source)
    assert(not lito.file_kind(dest), "conflicting executable " .. dest)
    install(path(ctx.package_root, source), dest, "755")
  end
  local symbols = options.debug_output and lito.temp_dir(ctx.work_dir)
  deploy(options, ctx, usr, arch, symbols)

  root_asset(appdir, options.desktop)
  local icon = root_asset(appdir, options.icon)
  if options.apprun then
    install(path(ctx.package_root, options.apprun), appdir .. "/AppRun", "755")
  else
    run("ln", { "-s", executable, appdir .. "/AppRun" })
  end
  -- appimagetool requires a bitmap for .DirIcon even when the desktop uses an SVG.
  local svg = icon:match("/([^/]+)%.svg$")
  if svg then
    assert(not lito.file_kind(appdir .. "/" .. svg .. ".png"), "conflicting bitmap for " .. icon)
    run("magick", { "-background", "none", "-size", "256x256", icon, "-resize", "256x256",
      "-depth", "8", "PNG32:" .. appdir .. "/" .. svg .. ".png" })
  end
  run("chmod", { "-R", "a+rX", appdir })

  -- zsyncmake embeds the output basename in the update metadata.
  local image = ctx.work_dir .. "/" .. options.output
  local args = { "APPIMAGE_EXTRACT_AND_RUN=1", "ARCH=" .. arch, pack }
  if runtime then
    table.insert(args, "--runtime-file")
    table.insert(args, path(ctx.package_root, runtime))
  end
  if options.no_appstream then
    table.insert(args, "--no-appstream")
  end
  if options.update_information then
    local update = options.update_information
    table.insert(args, "--updateinformation")
    table.insert(args, type(update) == "function" and update(arch) or update)
  end
  table.insert(args, appdir)
  table.insert(args, image)
  run("env", args, ctx.work_dir)
  if symbols then
    local archive = ctx.work_dir .. "/symbols.tar.zst"
    run("tar", { "--zstd", "-cf", archive, "-C", symbols, "usr" })
    lito.copy_file(archive, path(ctx.package_root, options.debug_output))
  end
  if options.zsync_output then
    lito.copy_file(image .. ".zsync", path(ctx.package_root, options.zsync_output))
  end
  if image ~= ctx.output then
    run("mv", { image, ctx.output })
  end
end

function appimage.package(options)
  assert(type(options.desktop) == "string" and type(options.icon) == "string", "desktop and icon are required")
  assert(not options.zsync_output or options.update_information, "zsync_output requires update_information")
  local recipe = {
    name = options.name or "appimage",
    output = options.output,
    run = function(ctx) build(options, ctx) end,
  }
  if options.install then
    assert(not options.binary and not options.prefix, "install conflicts with binary and prefix")
    assert(options.install.prefix == "usr", "AppImage requires install.prefix = 'usr'")
    assert(options.apprun, "an installed AppImage requires apprun")
    recipe.install = options.install
  else
    assert(type(options.binary) == "string" and options.binary:match("^bin:.+"), "binary must select a bin target")
    recipe.inputs = { options.binary }
  end
  lito.pack(recipe)
end

return appimage
