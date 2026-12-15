# To make Nimby easy to install, it depends only on system packages.
import std/[os, json, times, osproc, parseopt, strutils, strformat, streams,
  locks, deques, sets, sequtils, tables, tempfiles]

when defined(monkey):
  # Monkey mode: Randomly raise errors to test error handling and robustness.
  import std/random
  const MonkeyProbability = 10
  randomize()

const
  WorkerCount = 4
  lockDir = "nimbylock"
  workspaceFile = "nim.cfg"
  workspaceMarker = "# Managed by Nimby"
  legacyWorkspaceMarker = "# Created by Nimby"

type
  NimbyError* = object of CatchableError
  NimbleFileNotFound* = object of NimbyError

  Job = object
    name: string  ## Package name. The identity and the directory.
    spec: string
    stage: string  ## Temporary checkout for install jobs. Empty for lock-file sync.

  Dependency* = object
    name*: string
    url*: string
    fragment*: string
    op*: string
    version*: string

  NimbleFile* = ref object
    version*: string
    srcDir*: string
    bin*: seq[string]
    installDir*: string
    nimDependency*: Dependency
    dependencies*: seq[Dependency]

  Candidate = object
    package: NimbleFile
    destination: string
    staged: bool
    error: string

var
  verbose: bool = false
  global: bool = false
  yes: bool = false
  source: bool = false
  updatedGlobalPackages: bool = false
  timeStarted: float64

  printLock: Lock
  jobLock: Lock
  retryLock: Lock
  cloneLock: Lock

  jobQueue: Deque[Job]
  candidates: Table[string, Candidate]

  cloneCounter: int

initLock(jobLock)
initLock(printLock)
initLock(retryLock)
initLock(cloneLock)

template withLock(lock: Lock, body: untyped) =
  ## Acquire the lock and execute the body.
  acquire(lock)
  {.gcsafe.}:
    try:
      body
    finally:
      release(lock)

proc info(message: string) =
  ## Print an informational message if verbose is true.
  if verbose:
    # To prevent garbled output, lock the print lock.
    withLock(printLock):
      echo message

proc print(message: string) =
  ## Print a log message.
  # To prevent garbled output, lock the print lock.
  withLock(printLock):
    echo message

proc getGlobalNimbyDir(): string =
  ## Get Nimby's home directory: ~/.nimby unless NIMBY_HOME is set.
  let env = getEnv("NIMBY_HOME")
  if env.len == 0:
    "~/.nimby".expandTilde()
  else:
    env.expandTilde().absolutePath()

proc getGlobalPackagesDir(): string =
  ## Get the global packages directory.
  getGlobalNimbyDir() / "pkgs"

proc getLockDirPath(): string =
  getGlobalNimbyDir() / lockDir

proc acquireGlobalLock(): bool =
  # We use a directory because creating a directory is atomic and we can know
  # if it already existed or not. Checking for the existance of a file and then
  # creating it if needed is not atomic.
  let lockPath = getLockDirPath()
  # Create the parent directory if it doesn't exist.
  createDir(getGlobalNimbyDir())
  try:
    let alreadyExists = existsOrCreateDir(lockPath)
    return not alreadyExists
  except:
    return false

proc releaseGlobalLock() =
  let lockPath = getLockDirPath()
  removeDir(lockPath)

proc nimbyQuit(errorCode: int) =
  releaseGlobalLock()
  quit(errorCode)

proc nimbyQuit(errorMsg: string) =
  releaseGlobalLock()
  quit(errorMsg)

proc readFileSafe(fileName: string): string =
  ## Read the file and return the content.
  try:
    when defined(monkey):
      if rand(100) < MonkeyProbability:
        raise newException(NimbyError, "error reading file `" & fileName & "`: " & "Monkey error")
    return readFile(fileName)
  except:
    # Lock is normally not needed, but if we are retrying, lets be double safe.
    withLock(retryLock):
      for trying in 2 .. 3:
        print &"Try {trying} of 3: {getCurrentExceptionMsg()}"
        try:
          return readFile(fileName)
        except:
          sleep(100 * trying)
      raise newException(NimbyError, "error reading file `" & fileName & "`: " & getCurrentExceptionMsg())

proc writeFileSafe(fileName: string, content: string) =
  ## Write the file and return the content.
  try:
    when defined(monkey):
      if rand(100) < MonkeyProbability:
        raise newException(NimbyError, "error writing file `" & fileName & "`: " & "Monkey error")
    writeFile(fileName, content)
  except:
    # Lock is normally not needed, but if we are retrying, lets be double safe.
    withLock(retryLock):
      for trying in 2 .. 3:
        print &"Try {trying} of 3: {getCurrentExceptionMsg()}"
        try:
          writeFile(fileName, content)
          return
        except:
          sleep(100 * trying)
      raise newException(NimbyError, "error writing file `" & fileName & "`: " & getCurrentExceptionMsg())

proc hasMarker(content: string): bool =
  ## Check whether config text has a Nimby workspace marker.
  for line in content.splitLines():
    let stripped = line.strip()
    if stripped == workspaceMarker or stripped == legacyWorkspaceMarker:
      return true

proc createWorkspace*(path: string = getCurrentDir(), announce = true) =
  ## Create a Nimby workspace in exactly this directory.
  let nimCfgPath = path / workspaceFile
  if fileExists(nimCfgPath):
    var nimCfg = readFileSafe(nimCfgPath)
    if hasMarker(nimCfg):
      if announce:
        print &"Nimby workspace already exists: {path}"
      return
    if nimCfg.len > 0 and not nimCfg.endsWith("\n"):
      nimCfg.add "\n"
    writeFileSafe(nimCfgPath, workspaceMarker & "\n" & nimCfg)
  else:
    writeFileSafe(nimCfgPath, workspaceMarker & "\n")
  if announce:
    print &"Created Nimby workspace: {path}"

proc containsNimbleFile(path: string): bool =
  ## Check whether a directory contains a Nimble package file.
  for kind, child in walkDir(path):
    if kind == pcFile and child.endsWith(".nimble"):
      return true

proc findBoundary(startDir: string): string =
  ## Find the nearest Git checkout or Nimble package directory.
  var dir = startDir
  while true:
    if dirExists(dir / ".git") or containsNimbleFile(dir):
      return dir
    let parent = parentDir(dir)
    if parent == "" or parent == dir:
      return ""
    dir = parent

proc findWorkspace*(startDir: string = getCurrentDir(), autoCreate = true): string =
  ## Find the nearest Nimby workspace, or create one when safe.
  var dir = startDir
  while true:
    let nimCfgPath = dir / workspaceFile
    if fileExists(nimCfgPath) and hasMarker(readFileSafe(nimCfgPath)):
      return dir
    let parent = parentDir(dir)
    if parent == "" or parent == dir:
      break
    dir = parent

  if not autoCreate:
    nimbyQuit("No Nimby workspace found. Run `nimby create` in the directory you want as the workspace.")

  let boundary = findBoundary(startDir)
  if boundary != "":
    nimbyQuit(
      "No Nimby workspace found.\n" &
      &"Refusing to create one inside package or Git checkout: {boundary}\n" &
      "Run `nimby create` in the directory you want as the workspace."
    )

  createWorkspace(startDir, announce = false)
  return startDir

proc runOnce(exe: string, args: openArray[string] = []): string {.discardable.} =
  let command = exe & " " & args.join(" ")
  try:
    let
      p = startProcess(exe, args= @(args.toSeq), options={poUsePath})
      exitCode = p.waitForExit(-1)
      outstr = p.peekableOutputStream().readAll()
      errstr = p.peekableErrorStream().readAll()
    if exitCode != 0:
      print "> " & command
      print outstr
      print errstr
      raise newException(NimbyError, "error code: " & $p.peekExitCode())
    if errstr != "":
      print errstr
    result = outstr.strip()
    p.close()
  except:
    raise newException(NimbyError, "error running command `" & command & "`: " & $getCurrentExceptionMsg())

proc runSafe(exe: string, args: openArray[string]) =
  let command = exe & " " & args.join(" ")
  try:
    when defined(monkey):
      if rand(100) < MonkeyProbability:
        raise newException(NimbyError, "error starting process `" & command & "`: " & "Monkey error")
    runOnce(exe, args)
  except:
    withLock(retryLock):
      for trying in 2 .. 3:
        print &"Try {trying} of 3: {getCurrentExceptionMsg()}"
        try:
          runOnce(exe, args)
          return
        except:
          sleep(100 * trying)
      raise newException(NimbyError, "error running command `" & command & "`: " & getCurrentExceptionMsg())

proc timeStart() =
  ## Start the timer.
  timeStarted = epochTime()

proc timeEnd() =
  ## Stop the timer and print the time taken.
  let timeEnded = epochTime()
  let dt = timeEnded - timeStarted
  print &"Took: {dt:.2f} seconds"

proc writeVersion() =
  ## Print the version of Nimby.
  print "Nimby 0.2.5"

proc writeHelp() =
  ## Show the help message.
  print "Usage: nimby <subcommand> [options]"
  print "  ~ Minimal package manager for Nim. ~"
  print "    -g, --global Install packages in the global packages directory (~/.nimby unless NIMBY_HOME is set)"
  print "    -v, --version print the version of Nimby"
  print "    -h, --help show this help message"
  print "    -V, --verbose print verbose output"
  print "Package subcommands:"
  print "  create     create a Nimby workspace in the current directory"
  print "  install    install Nim packages into the current workspace"
  print "  update     update all Nim packages in the current directory"
  print "  remove     remove all Nim packages in the current directory"
  print "  list       list all Nim packages in the current directory"
  print "  tree       show all packages as a dependency tree"
  print "  doctor     diagnose all packages and fix linking issues"
  print "  lock       generate a lock file for a package"
  print "  sync       synchronize packages from a lock file"
  print "  use        install a Nim compiler version"
  print "  help       show this help message"
  print "Compiler subcommands:"
  print "  All verify packages are locked, then forward arguments to nim."
  print "  c          compile project to C code"
  print "  cpp        compile project to C++ code"
  print "  js         compile project to Javascript"
  print "  r          compile project and run with `arguments`"
  print "  e          run a Nimscript file"
  print "  doc        generate the documentation for inputfile"
  print "  check      checks the project for syntax and semantics"

proc isGitUrl*(candidate: string): bool =
  ## Check if a string is a git URL.
  let protocols = ["http://", "https://", "ssh://", "git+ssh://", "git@", "file://"]
  for protocol in protocols:
    if candidate.startsWith(protocol):
      return true
  return false

proc parseGitUrl*(raw: string): tuple[name: string, url: string, fragment: string] =
  ## Parse a git URL into its package name, clean URL, and fragment (branch/tag/commit).
  let
    parts = raw.split("#", maxsplit = 1)
    url = parts[0]
    fragment =
      if parts.len > 1 and parts[1] != "head":
        parts[1]
      else:
        ""
    cleanUrl =
      if url.endsWith(".git"):
        url[0..^5]
      else:
        url
    name = cleanUrl.split("/")[^1]
  result = (name, url, fragment)

proc parseNimbleFile*(fileName: string): NimbleFile =
  ## Parse the .nimble file and return a NimbleFile object.
  let nimble = readFileSafe(fileName)
  result = NimbleFile(installDir: fileName.parentDir())
  for line in nimble.splitLines():
    if line.startsWith("version"):
      result.version = line.split(" ")[^1].strip().replace("\"", "")
    elif line.startsWith("srcDir"):
      result.srcDir = line.split(" ")[^1].strip().replace("\"", "")
    elif line.startsWith("bin"):
      let raw = line.split("=", 1)[^1].strip()
      for item in raw.split(","):
        let binName = item.strip().replace("\"", "").replace("@[", "").replace("]", "")
        if binName != "":
          result.bin.add(binName)
    elif line.startsWith("requires"):
      var i = 9
      var dependency, op, version = ""
      while i < line.len and line[i] in [' ', '"']:
        inc i
      # A url spec can contain operator characters: the Windows short path
      # C:\Users\RUNNER~1 has a ~. Peek at the whole spec to decide whether
      # they end the name or belong to it.
      var peek = ""
      var j = i
      while j < line.len and line[j] notin [' ', '"']:
        peek.add(line[j])
        inc j
      let stops =
        if isGitUrl(peek): {' ', '"'}
        else: {'=', '<', '>', '~', '^', ' ', '"'}
      while i < line.len and line[i] notin stops:
        dependency.add(line[i])
        inc i
      while i < line.len and line[i] in [' ']:
        inc i
      while i < line.len and line[i] in ['=', '<', '>', '~', '^']:
        op.add(line[i])
        inc i
      while i < line.len and line[i] in [' ']:
        inc i
      while i < line.len and line[i] notin ['"']:
        version.add(line[i])
        inc i
      let parsed = if isGitUrl(dependency): parseGitUrl(dependency) else: (name: dependency, url: "", fragment: "")
      let dep = Dependency(
        name: parsed.name,
        url: parsed.url,
        fragment: parsed.fragment,
        op: op,
        version: version
      )
      if dep.name == "nim":
        result.nimDependency = dep
      else:
        result.dependencies.add(dep)
  return result

proc getNimbleFile(name: string): NimbleFile =
  ## Get the .nimble file for a package.
  let
    localPath = name / name & ".nimble"
    globalPath = getGlobalPackagesDir() / name / name & ".nimble"
  if fileExists(localPath):
    return parseNimbleFile(localPath)
  if fileExists(globalPath):
    return parseNimbleFile(globalPath)
  let errorMessage = &"Nimble file not found for package '{name}', searched paths:\n"
  let pathsMessage = &"  local:  {localPath}\n  global: {globalPath}"
  raise newException(NimbleFileNotFound, errorMessage & pathsMessage)

proc getGlobalPackages(): JsonNode =
  ## Fetch and return the global packages index (packages.json).
  let globalPackagesDir = getGlobalPackagesDir() / "packages"
  withLock(jobLock):
    if not updatedGlobalPackages:
      if not fileExists(globalPackagesDir / "packages.json"):
        info "Packages.json not found, cloning..."
        runOnce("git", ["clone", "https://github.com/nim-lang/packages.git", "--depth", "1", globalPackagesDir])
        updatedGlobalPackages = true
      else:
        if not updatedGlobalPackages:
          info "Packages.json found, pulling..."
          runSafe("git", ["-C", globalPackagesDir, "pull"])
        updatedGlobalPackages = true

  return readFileSafe(globalPackagesDir & "/packages.json").parseJson()

proc getGlobalPackage(name: string): JsonNode =
  ## Get a global package from the global packages.json file.
  let packages = getGlobalPackages()
  for p in packages:
    if p["name"].getStr() == name:
      return p

proc promptYesNo(message: string, defaultYes: bool = true): bool =
  ## Prompt the user for a [Y/n] confirmation.
  if yes:
    return true

  stdout.write message
  stdout.write if defaultYes: " [Y/n] " else: " [y/N] "
  let answer = stdin.readLine().strip.toLowerAscii

  if answer in ["yes", "y"]:
    true
  elif answer in ["no", "n"]:
    false
  else:
    defaultYes

proc packageSpec(dep: Dependency): string =
  if dep.url == "": dep.name
  elif dep.fragment == "": dep.url
  else: dep.url & "#" & dep.fragment

proc packageName(spec: string): string =
  if isGitUrl(spec): parseGitUrl(spec).name
  elif spec.endsWith(".nimble"): spec.splitFile().name
  else: spec

proc readGitHash(name: string): string =
  ## Read the Git hash of a package.
  let globalPath = getGlobalPackagesDir() / name
  for path in [name, globalPath]:
    if dirExists(path):
      return runOnce("git", ["-C", path, "rev-parse", "HEAD"])
  return ""

proc includeConfigPath(config: var string, directory: string) =
  let path = directory.replace("\\", "/")
  let option = &"--path:\"{path}\""
  if not config.contains(option):
    info "Adding nim.cfg line: " & option
    config.add(option & "\n")

proc addConfigDir(path: string) =
  ## Add a directory to the nim.cfg file.
  withLock(jobLock):
    if not fileExists(workspaceFile) or not hasMarker(readFileSafe(workspaceFile)):
      createWorkspace(getCurrentDir(), announce = false)
    var nimCfg = readFileSafe(workspaceFile)
    includeConfigPath(nimCfg, path)
    writeFileSafe(workspaceFile, nimCfg)

proc addConfigPackage(name: string) =
  ## Add a package to the nim.cfg file.
  try:
    let package = getNimbleFile(name)
    addConfigDir(package.installDir / package.srcDir)
  except NimbleFileNotFound as e:
    let errorMessage = &"Can't add package '{name}' to config.\n"
    nimbyQuit(errorMessage & e.msg)

proc removeConfigDir(path: string) =
  ## Remove a directory from the nim.cfg file.
  withLock(jobLock):
    var nimCfg = readFileSafe(workspaceFile)
    var lines = nimCfg.splitLines()
    for i, line in lines:
      if line.contains(&"--path:\"{path}\""):
        lines.delete(i)
        break
    nimCfg = lines.join("\n")
    writeFileSafe(workspaceFile, lines.join("\n"))

proc removeConfigPackage(name: string) =
  ## Remove the package from the nim.cfg file.
  try:
    let package = getNimbleFile(name)
    removeConfigDir(package.installDir / package.srcDir)
  except NimbleFileNotFound as e:
    let errorMessage = &"Can't remove package '{name}' from config.\n"
    nimbyQuit(errorMessage & e.msg)

proc isCleanRepo(path: string): bool =
  let outstr = runOnce("git", ["-C", path, "status", "--porcelain"])
  return outstr == ""

proc cloneTempPath(path: string): string =
  ## A unique staging directory next to path, so the move into place is a
  ## same-filesystem rename.
  var n: int
  # Not jobLock: getGlobalPackages clones while holding it.
  withLock(cloneLock):
    inc cloneCounter
    n = cloneCounter
  let
    parent = path.parentDir()
    base = ".nimby-tmp-" & path.extractFilename() & "-" &
      $getCurrentProcessId() & "-" & $n
  if parent == "":
    return base
  return parent / base

proc cloneRepo(rawUrl, path: string, nocheckout = false, branch = "", destination = "") =
  ## Clones a repo from a url into path, optionally on a target branch.
  ## Staged in a temp dir and moved into place, so path never exists
  ## half-populated.
  let
    (_, url, fragment) = parseGitUrl(rawUrl)
    resolvedBranch = if branch != "": branch else: fragment
    pinnedCommit = resolvedBranch.len in [40, 64] and resolvedBranch.allCharsInSet(HexDigits)
    tempPath = cloneTempPath(path)
  var gitArgs = @["clone", "--quiet"]
  if nocheckout or pinnedCommit:
    gitArgs.add "--no-checkout"
  gitArgs.add ["--recurse-submodules", "--shallow-submodules", "--depth", "1"]
  if resolvedBranch != "" and not pinnedCommit:
    gitArgs.add ["--branch", resolvedBranch]
  gitArgs.add [url, tempPath]

  removeDir(tempPath)

  let installPath = if destination.len > 0: destination else: path
  print &"Cloning into '{installPath}'..."

  try:
    runOnce("git", gitArgs)
  except CatchableError as first:
    print "Error cloning " & url
    print first.msg
    removeDir(tempPath)
    print "Retrying clone " & url
    sleep(100)
    try:
      runOnce("git", gitArgs)
    except CatchableError as second:
      removeDir(tempPath)
      raise second

  if pinnedCommit:
    try:
      runOnce("git", ["-C", tempPath, "fetch", "--quiet", "--depth", "1", "origin", resolvedBranch])
      runOnce("git", ["-C", tempPath, "checkout", "--quiet", "--detach", "FETCH_HEAD"])
      runOnce("git", ["-C", tempPath, "submodule", "update", "--init", "--recursive", "--depth", "1"])
    except CatchableError:
      removeDir(tempPath)
      raise

  try:
    moveDir(tempPath, path)
  except CatchableError as e:
    removeDir(tempPath)
    if not dirExists(path):
      raise e
    info &"Package already in place, discarded staged clone: {path}"

proc syncLockedPackage(spec: string) =
  # Install a locked package.
  let
    parts = spec.split(" ")
    name = parts[0]
    packageUrl = parts[2]
    packageGitHash = parts[3]
    packagePath =
      if global:
        getGlobalPackagesDir() / name
      else:
        name

  info &"Looking in directory: {packagePath}"

  if not dirExists(packagePath):
    # Clone the package from the URL at the given Git hash.
    cloneRepo(packageUrl, packagePath, nocheckout = true)
    runSafe("git", ["-C", packagePath, "fetch", "--depth", "1", "origin", packageGitHash])
    runOnce("git", ["-C", packagePath, "checkout", packageGitHash])
    print &"Installed package: {name}"
  else:
    if isCleanRepo(packagePath):
      # Check whether the package is at the given Git hash.
      let gitHash = readGitHash(name)
      if gitHash != packageGitHash:
        runSafe("git", ["-C", packagePath, "fetch", "--depth", "1", "origin", packageGitHash])
        runOnce("git", ["-C", packagePath, "checkout", packageGitHash])
        print &"Updated package: {name}"
      else:
        info &"Package {name} has the correct hash."
    else:
      nimbyQuit(&"Package {name} repo exists and has changes.")
  addConfigPackage(name)

proc normalizedUrl(url: string): string =
  result = url.strip(leading = false, chars = {'/'})
  result.removeSuffix(".git")

proc sameSource(a, b: string): bool =
  if a == b: return true
  if not isGitUrl(a) or not isGitUrl(b): return false
  let left = parseGitUrl(a)
  let right = parseGitUrl(b)
  left.fragment == right.fragment and normalizedUrl(left.url) == normalizedUrl(right.url)

proc inspectPackage(job: Job): Candidate =
  # Clone into staging until the complete graph establishes the winning source.
  if not isGitUrl(job.spec) and job.spec.endsWith(".nimble"):
    if not fileExists(job.spec):
      raise newException(NimbyError, "Local .nimble file not found: " & job.spec)
    result.package = parseNimbleFile(job.spec)
    result.destination = result.package.installDir
    if result.destination.isRelativeTo(getCurrentDir()):
      result.destination = relativePath(result.destination, getCurrentDir())
    return

  let name = job.name
  result.destination = if global: getGlobalPackagesDir() / name else: name
  let fromUrl = isGitUrl(job.spec)
  let (_, url, fragment) = parseGitUrl(job.spec)
  var path = result.destination
  if dirExists(path):
    if fromUrl:
      let origin = runOnce("git", ["-C", path, "config", "--get", "remote.origin.url"])
      if normalizedUrl(origin) != normalizedUrl(url):
        raise newException(NimbyError, &"Existing checkout {path} has a different origin than the required Git source")
      if fragment != "" and runOnce("git", ["-C", path, "rev-parse", "HEAD"]) !=
          runOnce("git", ["-C", path, "rev-parse", fragment & "^{commit}"]):
        raise newException(NimbyError, &"Existing checkout {path} does not match {fragment}")
  else:
    var sourceUrl = url
    if not fromUrl:
      let entry = getGlobalPackage(name)
      if entry == nil:
        raise newException(NimbyError, &"Package `{name}` not found in global packages.")
      if entry["method"].getStr() != "git":
        raise newException(NimbyError, &"Unsupported package method for {name}")
      sourceUrl = entry["url"].getStr()
    path = job.stage
    cloneRepo(sourceUrl, path, branch = fragment, destination = result.destination)
    result.staged = true

  let manifest = path / (name & ".nimble")
  if not fileExists(manifest):
    raise newException(NimbleFileNotFound, "Nimble file not found: " & manifest)
  result.package = parseNimbleFile(manifest)

proc worker(id: int) {.thread.} =
  while true:
    var job: Job
    withLock(jobLock):
      if jobQueue.len == 0: return
      job = jobQueue.popFirst()
    if job.stage == "":
      syncLockedPackage(job.spec)
    else:
      var candidate: Candidate
      try:
        candidate = inspectPackage(job)
      except CatchableError as e:
        candidate.error = e.msg
      withLock(jobLock):
        candidates[job.spec] = candidate

proc runJobs() =
  var threads: array[WorkerCount, Thread[int]]
  for i in 0 ..< WorkerCount:
    createThread(threads[i], worker, i)
  joinThreads(threads)

proc resolveInstall(roots: seq[string], staging: string) =
  # Re-walk the reachable manifests when a package declares a more specific
  # source. Only the final graph contributes directories and config entries.
  var preferred: Table[string, string]
  var previous: seq[Table[string, string]]
  while true:
    var wanted = roots
    var sources: Table[string, string]
    var selected: OrderedTable[string, string]
    var conflict = ""
    var index = 0
    while index < wanted.len:
      let requirement = wanted[index]
      inc index
      let name = packageName(requirement)
      if requirement != name:
        if name in sources and not sameSource(sources[name], requirement):
          conflict = &"Conflicting requirements for {name}: {sources[name]} and {requirement}"
        else:
          sources[name] = requirement
      if name in selected: continue
      let spec = preferred.getOrDefault(name, requirement)
      selected[name] = spec
      if spec in candidates:
        if candidates[spec].error == "":
          for dep in candidates[spec].package.dependencies:
            wanted.add(packageSpec(dep))
      else:
        let stage = staging / $(jobQueue.len + candidates.len)
        jobQueue.addLast(Job(name: name, spec: spec, stage: stage))

    if jobQueue.len > 0:
      runJobs()
      previous.setLen(0)
      continue

    if sources != preferred:
      if sources in previous:
        raise newException(NimbyError, "Dependency sources do not resolve to a consistent graph")
      previous.add(preferred)
      preferred = sources
      continue
    if conflict != "": raise newException(NimbyError, conflict)
    for spec in selected.values:
      if candidates[spec].error != "":
        raise newException(NimbyError, candidates[spec].error)
    var config = readFileSafe(workspaceFile)
    for spec in selected.values:
      let entry = candidates[spec]
      includeConfigPath(config, entry.destination / entry.package.srcDir)
    let configTemp = createTempFile(".nimby-config-", ".tmp", ".")
    configTemp.cfile.close()
    var moved: seq[Candidate]
    try:
      writeFileSafe(configTemp.path, config)
      for spec in selected.values:
        let entry = candidates[spec]
        if entry.staged:
          moveDir(entry.package.installDir, entry.destination)
          moved.add(entry)
      moveFile(configTemp.path, workspaceFile)
    except CatchableError:
      for entry in moved:
        moveDir(entry.destination, entry.package.installDir)
      raise
    finally:
      removeFile(configTemp.path)
    for name in selected.keys:
      print &"Installed package: {name}"
    return

proc normalizePathArgument(argument, startDir: string): string =
  ## Preserve path arguments relative to the user's original directory.
  if argument == "":
    return argument
  let candidate =
    if argument.isAbsolute:
      argument
    else:
      startDir / argument
  if fileExists(candidate) or dirExists(candidate):
    return candidate
  argument

proc prepareWorkspace() =
  ## Move to the nearest Nimby workspace root.
  setCurrentDir(findWorkspace(getCurrentDir()))

proc prepareWorkspace(argument: string): string =
  ## Move to the nearest Nimby workspace root and return a preserved path argument.
  let startDir = getCurrentDir()
  result = normalizePathArgument(argument, startDir)
  setCurrentDir(findWorkspace(startDir))

proc parseInstallArgs(arguments: seq[string]): seq[string] =
  ## Split package arguments by commas and trim shell-friendly separators.
  for argument in arguments:
    for spec in argument.split(','):
      let spec = spec.strip()
      if spec != "":
        result.add(spec)

proc installPackages(arguments: seq[string]) =
  ## Install packages.
  var specs = parseInstallArgs(arguments)

  if specs.len == 0:
    nimbyQuit("No package specified for install.")

  for spec in specs:
    if spec in [".", "./", ".\\"]:
      nimbyQuit("Refusing to install the current directory.")

  let startDir = getCurrentDir()
  for spec in specs.mitems:
    if spec.endsWith(".nimble"):
      spec = normalizePathArgument(spec, startDir)

  setCurrentDir(findWorkspace(startDir))
  timeStart()

  for spec in specs:
    print &"Installing package: {spec}"

    if dirExists(spec):
      nimbyQuit("Package already installed.")

  let parent = if global: getGlobalPackagesDir() else: "."
  createDir(parent)
  let staging = createTempDir(".nimby-install-", "", parent)
  try:
    try:
      resolveInstall(specs, staging)
    finally:
      removeDir(staging)
  except NimbyError as e:
    nimbyQuit(e.msg)

  timeEnd()
  nimbyQuit(0)

proc updatePackage(packageFilePath: string, name: string) =
  ## Update a package on a certain path
  let
    package = parseNimbleFile(packageFilePath)
    packagePath = package.installDir

  if not dirExists(packagePath):
    nimbyQuit(&"Package not found: {packagePath}")

  if runOnce("git", ["-C", packagePath, "rev-parse", "--abbrev-ref", "HEAD"]) == "HEAD":
    print &"Skipping detached checkout: {name}"
    return
  runSafe("git", ["-C", packagePath, "pull"])
  print &"Updated package: {name}"

proc updateSinglePackage(name: string) =
  ## Update a package.
  if name == "":
    let
      noPackageMsg = "No package to update specified.\n"
      updateAllMsg = "Update all packages with 'nimby update --all'"

    nimbyQuit(noPackageMsg & updateAllMsg)

  prepareWorkspace()

  let
    localPackage = name / name & ".nimble"
    globalPackage = getGlobalPackagesDir() / name / name & ".nimble"

  if fileExists(localPackage) and not global:
    updatePackage(localPackage, name)
  elif fileExists(globalPackage):
    updatePackage(globalPackage, name & "(global)")
  else:
    let
      errorMessage =
        &"Can't update package '{name}'. Package not found in local " &
        "or global directories.\n"
      pathsMessage =
        &"Searched paths:\n"&
        &"  local:  {localPackage}\n" &
        &"  global: {globalPackage}"
    nimbyQuit(errorMessage & pathsMessage)

proc walkPackages(path: string): seq[tuple[path: string, name: string]] =
  let
    walk = path.walkDir.toSeq
    dirs = walk.filterIt(it.kind == pcDir).mapIt(it[1])
    nimbles = dirs.mapIt((path: it / it.splitFile[1] & ".nimble", name: it.splitFile[1]))
  result = nimbles.filterIt(fileExists(it.path))

proc updateAllPackages() =
  ## Update all packages.
  prepareWorkspace()

  var prompt =
    "This will update all packages, including global packages that affect " &
    "all workspaces.\nContinue?"

  if not promptYesNo(prompt):
    nimbyQuit("Aborted.")

  for package in getGlobalPackagesDir().walkPackages:
    updatePackage(package.path, package.name & " (global)")

  for package in ".".walkPackages:
    updatePackage(package.path, package.name)

proc removePackage(name: string) =
  ## Remove a package.
  if name == "":
    nimbyQuit("No package specified for removal")
  prepareWorkspace()
  info &"Removing package: {name}"
  removeConfigPackage(name)
  try:
    let package = getNimbleFile(name)
    let packagePath = package.installDir
    if not dirExists(packagePath):
      nimbyQuit(&"Package not found: {packagePath}")
    removeDir(packagePath)
    print &"Removed package: {name}"
  except NimbleFileNotFound as e:
    let errorMessage = &"Can't remove package '{name}'.\n"
    nimbyQuit(errorMessage & e.msg)

proc packageOrigin(package: NimbleFile, name: string): string =
  # Lock the checkout we actually used, including forks. A local manifest
  # can also refer to an unpacked package with no Git remote.
  let path = package.installDir
  if dirExists(path / ".git") or fileExists(path / ".git"):
    let remotes = runOnce("git", ["-C", path, "remote"]).splitLines()
    if "origin" in remotes:
      result = runOnce("git", ["-C", path, "config", "--get", "remote.origin.url"])
      # HTTPS remotes can embed credentials. Keep those out of lock files.
      if result.startsWith("https://") or result.startsWith("http://"):
        let hostStart = result.find("://") + 3
        let pathStart = result.find('/', hostStart)
        let userEnd = result.find('@', hostStart)
        if userEnd >= 0 and (pathStart < 0 or userEnd < pathStart):
          result.delete(hostStart .. userEnd)
      return
  let entry = getGlobalPackage(name)
  if entry != nil: return entry["url"].getStr().strip(leading = false, chars = {'/'})

proc listPackage(name: string) =
  ## List a package.
  try:
    let
      package = getNimbleFile(name)
      packageVersion = package.version
      gitUrl = packageOrigin(package, name)
      gitHash = readGitHash(name)
    print &"{name} {packageVersion} {gitUrl} {gitHash}"
  except NimbleFileNotFound:
    discard

proc listPackages(name: string) =
  ## List all packages in the workspace.
  prepareWorkspace()
  if name != "":
    listPackage(name)
  else:
    for dir in [".", getGlobalPackagesDir()]:
      for kind, path in walkDir(dir):
        if kind == pcDir:
          listPackage(path.extractFilename())

proc treePackage(name, indent: string) =
  ## Walk the tree of a package.
  try:
    let
      nimbleFile = getNimbleFile(name)
      packageVersion = nimbleFile.version
    print &"{indent}{name} {packageVersion}"
    for dependency in nimbleFile.dependencies:
      treePackage(dependency.name, indent & "  ")
  except NimbleFileNotFound:
    discard

proc treePackages(name: string) =
  ## Tree the package dependencies.
  prepareWorkspace()
  if name != "":
    treePackage(name, "")
  else:
    for dir in [".", getGlobalPackagesDir()]:
      for kind, path in walkDir(dir):
        if kind == pcDir:
          treePackage(path.extractFilename(), "")

proc checkMissingDeps(name: string) =
  ## Check that all dependencies listed in .nimble are present.
  let nimblePath = name / name & ".nimble"
  if not fileExists(nimblePath):
    print &"Package `{name}` has no .nimble file"
    print &"  Run: 'nimby remove {name}'"
    return
  let nimbleFile = parseNimbleFile(nimblePath)
  for dependency in nimbleFile.dependencies:
    if not dirExists(dependency.name):
      print &"Dependency `{dependency.name}` not found for package `{name}`"
      print &"  Run: 'nimby install {dependency.name}'"

proc checkNimCfgLinking(name: string) =
  ## Check that the package has a --path entry in nim.cfg.
  let nimCfg = readFileSafe(workspaceFile)
  if not nimCfg.contains(&"--path:\"{name}/") and not nimCfg.contains(&"--path:\"{name}\""):
    print &"Package `{name}` not linked in nim.cfg"
    print &"  Run: 'nimby install {name}'"

proc checkNimCfgFormat(lines: seq[string]): seq[string] =
  ## Check nim.cfg lines are valid --path entries, return package names.
  for line in lines[1 .. lines.high]:
    if line.startsWith("--path:\""):
      var stop = line.find('/')
      if stop == -1:
        stop = line.high
      result.add(line[8 .. stop - 1])
    else:
      if line != "":
        print &"Unexpected line in nim.cfg: \"{line}\""
        print &"  Remove the line manually from nim.cfg"

proc checkPackageDirExists(name: string) =
  ## Check that the package directory exists on disk.
  if not dirExists(name):
    print &"Package `{name}` is linked in nim.cfg but missing from disk"
    print &"  Run: 'nimby install {name}'"

proc checkOrphanDirs(names: seq[string]) =
  ## Check for directories not referenced in nim.cfg.
  var orphans: seq[string]
  for kind, path in walkDir("."):
    if kind == pcDir:
      let dir = path.extractFilename()
      if dir notin names:
        orphans.add(dir)
  if orphans.len > 0:
    print &"{orphans.len} dir(s) not linked in nim.cfg:"
    for dir in orphans:
      print &"  {dir}/"
    print &"  Run: 'nimby install <package>' to link, or remove the directory"

proc doctorPackage(name: string) =
  ## Diagnose packages and fix configuration issues.
  let workspace = findWorkspace(getCurrentDir(), autoCreate = false)
  setCurrentDir(workspace)

  if name != "":
    if not dirExists(name):
      nimbyQuit(&"Package `{name}` not found")
    checkMissingDeps(name)
    checkNimCfgLinking(name)
    return

  let lines = readFile(workspaceFile).split('\n')
  let packageNames = checkNimCfgFormat(lines)

  for packageName in packageNames:
    checkPackageDirExists(packageName)
    checkMissingDeps(packageName)
    checkNimCfgLinking(packageName)

  checkOrphanDirs(packageNames)

proc lockPackage(name: string) =
  ## Generate a lock file for a package.
  prepareWorkspace()
  try:
    var listedDeps = @[name]

    proc walkDeps(name: string, root: bool) =
      var package = getNimbleFile(name)

      if not root:
        let
          url = packageOrigin(package, name)
          version = package.version
          gitHash = readGitHash(name)
        print &"{name} {version} {url} {gitHash}"
        listedDeps.add(name)

      for dependency in package.dependencies:
        if dependency.name notin listedDeps:
          walkDeps(dependency.name, false)
    walkDeps(name, true)
  except NimbleFileNotFound as e:
    let errorMessage = &"Can't generate a lock file for '{name}'\n"
    nimbyQuit(errorMessage & e.msg)

proc verifyAndRun(nimCommand: string, arguments: seq[string]) =
  let dir = getCurrentDir()
  let lockPath = dir / "nimby.lock"
  if not fileExists(lockPath):
    nimbyQuit("No nimby.lock file found in the current directory")

  let workspace = findWorkspace(dir, autoCreate = false)

  for line in readFileSafe(lockPath).splitLines():
    let parts = line.split(" ")
    if parts.len != 4:
      continue
    let
      name = parts[0]
      expectedHash = parts[3]
      packagePath = workspace / name
    if not dirExists(packagePath):
      nimbyQuit(&"Dependency `{name}` not found in workspace")
    if not isCleanRepo(packagePath):
      nimbyQuit(&"Dependency `{name}` has uncommitted changes")
    let actualHash = runOnce("git", ["-C", packagePath, "rev-parse", "HEAD"])
    if actualHash != expectedHash:
      nimbyQuit(&"Dependency `{name}` is not at the locked commit")

  let nimbyDir = getGlobalNimbyDir()
  let nimBin = nimbyDir / "nim" / "bin" / addFileExt("nim", ExeExt)
  if not fileExists(nimBin):
    nimbyQuit(
      &"Nim is not installed at: {nimbyDir}\n" &
      "  Run: `nimby use <version>` to install it."
    )

  let output = runOnce(nimBin, @[nimCommand] & arguments)
  if output != "":
    print output

proc syncPackage(path: string) =
  ## Synchronize packages from a lock file.
  let lockPath = prepareWorkspace(path)

  info &"Syncing lock file: {lockPath}"
  timeStart()

  if not fileExists(lockPath):
    nimbyQuit(&"Package lock file `{lockPath}` not found")

  var queued: HashSet[string]
  for line in readFileSafe(lockPath).splitLines():
    let parts = line.split(" ")
    if parts.len != 4:
      continue
    info "Syncing package: " & line
    if not queued.containsOrIncl(parts[0]):
      jobQueue.addLast(Job(name: parts[0], spec: line))

  runJobs()

  timeEnd()
  nimbyQuit(0)

proc installNim(nimVersion: string) =
  ## Install a specific version of Nim.
  info &"Installing Nim: {nimVersion}"
  let nimbyDir = getGlobalNimbyDir()
  if not dirExists(nimbyDir):
    createDir(nimbyDir)
  let installDir = nimbyDir / ("nim-" & nimVersion)

  if dirExists(installDir):
    info &"Nim {nimVersion} already downloaded at: {installDir}"
  else:
    createDir(installDir)

    let previousDir = getCurrentDir()
    setCurrentDir(installDir)

    if source:
      runOnce("git", ["clone", "https://github.com/nim-lang/Nim.git", "--branch", &"v{nimVersion}", "--depth", "1", installDir])
      setCurrentDir(installDir)
      when defined(windows):
        runSafe("build_all.bat", [])
      else:
        runSafe("./build_all.sh", [])
      let keepDirsAndFiles = @[
          "bin",
          "compiler",
          "config",
          "lib",
          "copying.txt"
      ]
      for kind, path in walkDir(installDir):
        if path.extractFilename() notin keepDirsAndFiles:
          info &"Cleaning up: {path}"
          if kind == pcDir:
            removeDir(path)
          else:
            removeFile(path)
    else:
      when defined(windows):
        let url = &"https://github.com/treeform/nimby-nim-builds/releases/download/{nimVersion}/nim-{nimVersion}-Windows-X64.zip"
        print &"Downloading: {url}"
        runSafe("curl", ["-sSL", url, "-o", "nim.zip"])
        runSafe("powershell", ["-NoProfile", "-Command", "Expand-Archive -Force -Path nim.zip -DestinationPath ."])
        let extractedDir = &"nim-{nimVersion}-Windows-X64"
        if dirExists(extractedDir):
          for kind, path in walkDir(extractedDir):
            let entryName = path.extractFilename()
            if kind == pcDir:
              moveDir(extractedDir / entryName, installDir / entryName)
            else:
              moveFile(extractedDir / entryName, installDir / entryName)
          removeDir(extractedDir)

      elif defined(macosx):
        let url = &"https://github.com/treeform/nimby-nim-builds/releases/download/{nimVersion}/nim-{nimVersion}-macOS-ARM64.tar.gz"
        print &"Downloading: {url}"
        runSafe("curl", ["-sSL", url, "-o", "nim.tar.gz"])
        print "Extracting the Nim compiler"
        runSafe("tar", ["xf", "nim.tar.gz", "--strip-components=1"])

      elif defined(linux):
        when defined(arm64):
          let url = &"https://github.com/treeform/nimby-nim-builds/releases/download/{nimVersion}/nim-{nimVersion}-Linux-ARM64.tar.gz"
        else:
          let url = &"https://github.com/treeform/nimby-nim-builds/releases/download/{nimVersion}/nim-{nimVersion}-Linux-X64.tar.gz"
        print &"Downloading: {url}"
        runSafe("curl", ["-sSL", url, "-o", "nim.tar.gz"])
        print "Extracting the Nim compiler"
        runSafe("tar", ["xf", "nim.tar.gz", "--strip-components=1"])

      else:
        nimbyQuit "Unsupported platform for Nim installation"

    setCurrentDir(previousDir)
    print &"Installed Nim {nimVersion} to: {installDir}"

  # copy nim-{nimVersion} to global nim directory
  let versionNimDir = nimbyDir / "nim-" & nimVersion
  let globalNimDir = nimbyDir / "nim"
  removeDir(globalNimDir)
  copyDir(versionNimDir, globalNimDir)
  print &"Copied {versionNimDir} to {globalNimDir}"

  when not defined(windows):
    # Make sure the Nim binary is executable.
    runSafe("chmod", ["+x", globalNimDir / "bin" / "nim"])

  # Tell the user a single PATH change they can run now.
  let pathEnv = getEnv("PATH")
  let binPath = nimbyDir / "nim" / "bin"
  info &"Checking if Nim is in the PATH: {pathEnv}"
  if not pathEnv.contains(binPath):
    print "Add Nim to your PATH for this session with one of:"
    when defined(windows):
      let winBin = (binPath.replace("/", "\\"))
      print &"$env:PATH = \"{winBin};$env:PATH\"   # PowerShell"
    else:
      print &"export PATH=\"{binPath}:$PATH\"      # bash/zsh"
      print &"fish_add_path {binPath}              # fish"

when isMainModule:
  writeVersion()

  var
    subcommand, argument: string
    arguments: seq[string]
    all = false
    p = initOptParser()
  let params = commandLineParams()
  const nimCommands = ["c", "cpp", "js", "r", "e", "doc", "check"]
  if params.len > 0 and params[0] in nimCommands:
    subcommand = params[0]
    arguments = params[1..^1]
  else:
    for kind, key, val in p.getopt():
      case kind
      of cmdArgument:
        if subcommand == "":
          subcommand = key
        else:
          argument = key
          arguments.add(key)
      of cmdLongOption, cmdShortOption:
        case key
        of "help", "h":
          writeHelp()
          quit(0)
        of "version", "v":
          quit(0)
        of "verbose", "V":
          verbose = true
        of "global", "g":
          print "Using global packages directory."
          global = true
          if not dirExists(getGlobalPackagesDir()):
            info &"Creating global packages directory: {getGlobalPackagesDir()}"
            createDir(getGlobalPackagesDir())
        of "source", "s":
          source = true
        of "all", "a":
          all = true
        of "yes", "y":
          yes = true
        else:
          print "Unknown option: " & key
          quit(1)
      of cmdEnd:
        assert(false) # cannot happen

  if not acquireGlobalLock():
    quit("Nimby is already running, delete " & getGlobalNimbyDir() / lockDir & " to release lock")

  try:
    case subcommand
      of "": writeHelp()
      of "create": createWorkspace()
      of "install": installPackages(arguments)
      of "sync": syncPackage(argument)
      of "update":
        if all:
          updateAllPackages()
        else:
          updateSinglePackage(argument)
      of "remove", "uninstall": removePackage(argument)
      of "list": listPackages(argument)
      of "tree": treePackages(argument)
      of "c", "cpp", "js", "r", "e", "doc", "check": verifyAndRun(subcommand, arguments)
      of "lock": lockPackage(argument)
      of "use": installNim(argument)
      of "doctor": doctorPackage(argument)
      of "help": writeHelp()
      else:
        nimbyQuit("Invalid command")
  finally:
    releaseGlobalLock()
