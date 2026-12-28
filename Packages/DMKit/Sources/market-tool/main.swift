import Foundation

// market-tool: maintainer CLI for plugin markets (pack bundles, build/sign/verify index.json).
// Runs on macOS and Linux.

let usage = """
usage: market-tool <command> [options]

For plugin authors:

  publish <plugin-dir> --store <owner/repo> [--list <name>] [--key <file.pub>] [--yes]
          [--prebuilt <plugin.tar or folder> [--closed-source]]
      Release the plugin and open a pull request at the store: build the bundle, sign a release commit
      that names it, push it as a tag, and send the registry file. With --prebuilt, your own build is
      uploaded to your GitHub release and the store takes it as it is. Asks before anything is pushed.
      Needs git, GitHub's gh, and docker when the plugin has a build command.
  release <plugin-dir> --out <dir> [--key <file.pub>] [--entry <plugins/id.json>] [--repo <https url>]
          [--prebuilt <plugin.tar or folder> [--prebuilt-url <url>] [--closed-source]]
      The same without the network: writes the bundle, <id>.commit and the registry file <id>.json,
      and makes the tag. --entry is the plugin's current registry file (needed for ports).
  build <plugin-dir> --out <plugin.tar> [--entry <plugins/id.json>] [--work <dir>] [--report <file.md>]
      Only build the bundle: the committed files, in the container and with the command of the
      plugin's indium-build.json. Prints sha256= and size=. For a userscript its @require and @resource
      files are fetched and checked too; --report writes the review report (Markdown) and lists files
      without a pinned hash there instead of failing.
  pack <plugin-dir> <out.tar>
      Only pack a folder: the same files always give the same file.

For stores (what the template's scripts call):

  keygen
      Print a new base64 Ed25519 private key, public key and key fingerprint.
  pubkey (--key-file <file> | --key-env <VAR>)
      Print the public key for a private key.
  check-entry [--market <market.json> --list <name>] <plugins/id.json> ...
      Validate registry files, and that the list takes them.
  reuse <plugins/id.json> --previous <index.json> --out <plugin.tar> --commit-out <file>
      Prints reused=true and writes the published bundle and release commit when the file still points
      at the same release. Check the index's signature first (verify --allow-expired).
  fetch-prebuilt <plugins/id.json> --commit <file> --out <plugin.tar> [--market <market.json> --list <name>]
      Download the author's bundle; it must be the one the release commit names. Nothing in it is run.
  describe <plugins/id.json> --commit <file> --bundle <plugin.tar> [--previous <index.json>]
           [--market <market.json> --list <name>]
      Check the author's signature on the bundle and print the index entry it gets (JSON).
      <file> is what `git cat-file commit <sha>` prints.
  check-update <old plugins/id.json> <new plugins/id.json> --commit <file> --bundle <plugin.tar>
               --previous <index.json> --market <market.json> --list <name>
      Prints "auto" when the list approves such an update by itself; else why not, and exits with 3.
  build-index --registry <dir> --bundles <dir> --market-id <id> --market-name <name>
              --serial <n> --bundle-url <url> [--bundle-url <mirror> ...]
              [--expires-days 30] [--homepage <url>] [--skip-missing] [--index-name index.json]
              [--previous <published index.json> [--previous-pubkey <key>]]
              [--market <market.json> --list <name>] --out <dir>
      Read <registry>/plugins/*.json, <bundles>/<id>.tar and <id>.commit, write <out>/<index-name> and
      <out>/bundles/<sha256>.tar, and the plugins' icons to <out>/icons/. In --bundle-url, {id}, {version} and {sha256} are filled in; without
      any it is a prefix for <sha256>.tar. With --previous, every plugin in the published index must
      still be listed, no published version may change, and the serial must be higher.
  sign (--key-file <file> | --key-env <VAR>) <index.json>
      Write <index.json>.sig (base64 Ed25519 signature over the exact file bytes).
  verify --pubkey <base64> [--allow-expired] <index.json>
      Check signature, format and expiry the same way the app does.
"""

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    print(usage)
    exit(2)
}

do {
    let rest = Array(arguments.dropFirst())
    switch command {
    case "keygen": Commands.keygen()
    case "build": try Commands.build(Arguments(rest))
    case "release": try Commands.release(Arguments(rest, flags: ["closed-source"]))
    case "publish": try Commands.publish(Arguments(rest, flags: ["closed-source", "yes"]))
    case "describe": try Commands.describe(Arguments(rest))
    case "check-update": try Commands.checkUpdate(Arguments(rest))
    case "fetch-prebuilt": try Commands.fetchPrebuilt(Arguments(rest))
    case "reuse": try Commands.reuse(Arguments(rest))
    case "pack": try Commands.pack(Arguments(rest))
    case "build-index": try Commands.buildIndex(Arguments(rest, flags: ["skip-missing"]))
    case "pubkey": try Commands.pubkey(Arguments(rest))
    case "sign": try Commands.sign(Arguments(rest))
    case "verify": try Commands.verify(Arguments(rest, flags: ["allow-expired"]))
    case "check-entry": try Commands.checkEntry(Arguments(rest))
    case "help", "-h", "--help": print(usage)
    default:
        printError("unknown command \(command)\n\n\(usage)")
        exit(2)
    }
} catch let error as Arguments.UsageError {
    printError("error: \(error.description)\n\n\(usage)")
    exit(2)
} catch {
    printError("error: \(error.localizedDescription)")
    exit(1)
}
