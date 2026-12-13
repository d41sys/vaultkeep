import Foundation

/// Output produced by executing a single `vaultkeep` CLI invocation.
public struct CLIResult: Equatable, Sendable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String

    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Pure, platform-independent argument parser and command executor for the `vaultkeep` CLI.
///
/// Security invariants:
/// - Never accepts passwords as CLI arguments (`--password`, `-p`, `--password=*`, `-p=*` are rejected).
/// - Never reads passwords from environment variables.
/// - Opens vaults strictly read-only (`UnlockedVault.open`) with zero disk cache and zero network I/O.
/// - Redacts passwords, TOTP secrets, and secret custom fields by default (`••••••••`).
public enum VaultCLIEngine {
    public static let redactedValue = "••••••••"

    public static let rejectedPasswordFlagMessage =
        "Error: Passing master passwords on the command line is disabled for security. Use the interactive TTY prompt or --password-stdin."

    public static let usageText = """
    Usage:
      vaultkeep [global options] <command> [command options]

    Global Options:
      --vault <path>       Path to encrypted .vaultkeep file
      --password-stdin     Read master password from stdin (bounded to 4096 bytes)
      --json               Emit structured JSON output
      -h, --help           Show this help message

    Commands:
      status               Show vault metadata and credential counts (read-only)
      list                 List live credentials with secrets redacted
      search <query>       Search credentials by title, username, URL, or tag (secrets redacted)
      get <query>          Inspect one credential (redacted unless --reveal or --field password|totp)
                           Options: --reveal, --field username|password|totp|url|notes
      totp <query>         Generate current TOTP code for one credential
      generate             Generate a random password or passphrase (no vault required)
                           Options: --length <N> [--no-symbols] [--exclude-ambiguous]
                                    --passphrase [--words <N>] [--separator <str>] [--capitalize] [--include-digit]
      scan [path]          Scan local directory for plaintext .env secrets & unencrypted SSH keys
                           Options: --max-depth <N> --max-files <N> --max-file-size <bytes>

    Security:
      Passing master passwords via CLI flags (--password / -p) or environment variables is disabled.
      Commands that match more than one credential (`get`, `totp`) exit with code 2.
    """

    public enum GetField: String, CaseIterable, Sendable {
        case username
        case password
        case totp
        case url
        case notes
    }

    public typealias PasswordProvider = (_ useStdin: Bool) throws -> String
    public typealias VaultDataLoader = (_ path: String) throws -> Data

    public static func run(
        arguments: [String],
        defaultVaultPath: @autoclosure () -> String,
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        now: Date = Date(),
        loadVaultData: VaultDataLoader = { path in try Data(contentsOf: URL(fileURLWithPath: path)) },
        readPassword: PasswordProvider
    ) -> CLIResult {
        // Enforce rejected password flags unconditionally before any command parsing.
        if containsRejectedPasswordFlag(arguments) {
            return CLIResult(exitCode: 1, stderr: rejectedPasswordFlagMessage)
        }

        let parsed: ParsedInvocation
        do {
            parsed = try parse(arguments: arguments)
        } catch let err as ParseError {
            return CLIResult(exitCode: 1, stderr: "Error: \(err.message)")
        } catch {
            return CLIResult(exitCode: 1, stderr: "Error: \(error.localizedDescription)")
        }

        switch parsed.command {
        case .help:
            return CLIResult(exitCode: 0, stdout: usageText)
        case .generate(let genOptions):
            return executeGenerate(genOptions, asJSON: parsed.json)
        case .scan(let scanCommand):
            return executeScan(scanCommand, currentDirectory: currentDirectory, asJSON: parsed.json)
        case .status:
            let vaultPath = resolvedVaultPath(parsed.vaultPath, fallback: defaultVaultPath())
            return withUnlockedVault(
                path: vaultPath,
                useStdin: parsed.passwordStdin,
                loadVaultData: loadVaultData,
                readPassword: readPassword
            ) { vault in
                executeStatus(vault: vault, vaultPath: vaultPath, asJSON: parsed.json)
            }
        case .list:
            let vaultPath = resolvedVaultPath(parsed.vaultPath, fallback: defaultVaultPath())
            return withUnlockedVault(
                path: vaultPath,
                useStdin: parsed.passwordStdin,
                loadVaultData: loadVaultData,
                readPassword: readPassword
            ) { vault in
                executeList(credentials: vault.credentials, asJSON: parsed.json)
            }
        case .search(let query):
            let vaultPath = resolvedVaultPath(parsed.vaultPath, fallback: defaultVaultPath())
            return withUnlockedVault(
                path: vaultPath,
                useStdin: parsed.passwordStdin,
                loadVaultData: loadVaultData,
                readPassword: readPassword
            ) { vault in
                let matches = searchCredentials(in: vault, query: query)
                return executeList(credentials: matches, asJSON: parsed.json)
            }
        case .get(let query, let reveal, let field):
            let vaultPath = resolvedVaultPath(parsed.vaultPath, fallback: defaultVaultPath())
            return withUnlockedVault(
                path: vaultPath,
                useStdin: parsed.passwordStdin,
                loadVaultData: loadVaultData,
                readPassword: readPassword
            ) { vault in
                executeGet(vault: vault, query: query, reveal: reveal, field: field, now: now, asJSON: parsed.json)
            }
        case .totp(let query):
            let vaultPath = resolvedVaultPath(parsed.vaultPath, fallback: defaultVaultPath())
            return withUnlockedVault(
                path: vaultPath,
                useStdin: parsed.passwordStdin,
                loadVaultData: loadVaultData,
                readPassword: readPassword
            ) { vault in
                executeTOTP(vault: vault, query: query, now: now, asJSON: parsed.json)
            }
        }
    }

    // MARK: - Argument Parsing

    static func containsRejectedPasswordFlag(_ arguments: [String]) -> Bool {
        for arg in arguments {
            if arg == "--password" || arg == "-p" || arg.hasPrefix("--password=") || arg.hasPrefix("-p=") {
                return true
            }
        }
        return false
    }

    private enum Command {
        case help
        case status
        case list
        case search(query: String)
        case get(query: String, reveal: Bool, field: GetField?)
        case totp(query: String)
        case generate(GenerateOptions)
        case scan(ScanCommand)
    }

    private struct GenerateOptions {
        var passphrase = false
        var length: Int?
        var words: Int?
        var separator = "-"
        var capitalize = false
        var includeDigit = false
        var includeSymbols = true
        var excludeAmbiguous = false
    }

    private struct ScanCommand {
        var path: String?
        var options = LocalSecretScanner.Options()
    }

    private struct ParsedInvocation {
        var vaultPath: String?
        var passwordStdin = false
        var json = false
        var command: Command
    }

    private struct ParseError: Error {
        var message: String
    }

    private static func parse(arguments: [String]) throws -> ParsedInvocation {
        var vaultPath: String?
        var passwordStdin = false
        var json = false
        var helpRequested = false
        var remaining: [String] = []

        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            if arg == "--vault" {
                guard i + 1 < arguments.count else {
                    throw ParseError(message: "Missing value for --vault.")
                }
                vaultPath = arguments[i + 1]
                i += 2
            } else if arg.hasPrefix("--vault=") {
                let value = String(arg.dropFirst("--vault=".count))
                guard !value.isEmpty else { throw ParseError(message: "Missing value for --vault.") }
                vaultPath = value
                i += 1
            } else if arg == "--password-stdin" {
                passwordStdin = true
                i += 1
            } else if arg == "--json" {
                json = true
                i += 1
            } else if arg == "-h" || arg == "--help" {
                helpRequested = true
                i += 1
            } else {
                remaining.append(arg)
                i += 1
            }
        }

        if helpRequested || remaining.first == "help" {
            return ParsedInvocation(vaultPath: vaultPath, passwordStdin: passwordStdin, json: json, command: .help)
        }

        guard let subcommand = remaining.first else {
            throw ParseError(message: "No command specified. Run `vaultkeep --help` for usage.")
        }

        let subArgs = Array(remaining.dropFirst())
        let command: Command

        switch subcommand {
        case "status":
            guard subArgs.isEmpty else {
                throw ParseError(message: "Unexpected argument '\(subArgs[0])' for status.")
            }
            command = .status

        case "list":
            guard subArgs.isEmpty else {
                throw ParseError(message: "Unexpected argument '\(subArgs[0])' for list.")
            }
            command = .list

        case "search":
            let positional = try parseNoFlags(subArgs, commandName: "search")
            guard positional.count == 1, !positional[0].isEmpty else {
                throw ParseError(message: "Usage: vaultkeep search <query>")
            }
            command = .search(query: positional[0])

        case "get":
            var reveal = false
            var field: GetField?
            var positional: [String] = []
            var idx = 0
            while idx < subArgs.count {
                let a = subArgs[idx]
                if a == "--reveal" {
                    reveal = true
                    idx += 1
                } else if a == "--field" {
                    guard idx + 1 < subArgs.count else {
                        throw ParseError(message: "Missing value for --field. Expected one of: username, password, totp, url, notes.")
                    }
                    field = try parseField(subArgs[idx + 1])
                    idx += 2
                } else if a.hasPrefix("--field=") {
                    let raw = String(a.dropFirst("--field=".count))
                    field = try parseField(raw)
                    idx += 1
                } else if a.hasPrefix("-") {
                    throw ParseError(message: "Unknown option '\(a)' for get.")
                } else {
                    positional.append(a)
                    idx += 1
                }
            }
            guard positional.count == 1, !positional[0].isEmpty else {
                throw ParseError(message: "Usage: vaultkeep get <query> [--reveal] [--field username|password|totp|url|notes]")
            }
            command = .get(query: positional[0], reveal: reveal, field: field)

        case "totp":
            let positional = try parseNoFlags(subArgs, commandName: "totp")
            guard positional.count == 1, !positional[0].isEmpty else {
                throw ParseError(message: "Usage: vaultkeep totp <query>")
            }
            command = .totp(query: positional[0])

        case "generate":
            command = .generate(try parseGenerateOptions(subArgs))

        case "scan":
            command = .scan(try parseScanCommand(subArgs))

        default:
            throw ParseError(message: "Unknown command '\(subcommand)'. Run `vaultkeep --help` for usage.")
        }

        return ParsedInvocation(vaultPath: vaultPath, passwordStdin: passwordStdin, json: json, command: command)
    }

    private static func parseNoFlags(_ args: [String], commandName: String) throws -> [String] {
        var positional: [String] = []
        for arg in args {
            if arg.hasPrefix("-") {
                throw ParseError(message: "Unknown option '\(arg)' for \(commandName).")
            }
            positional.append(arg)
        }
        return positional
    }

    private static func parseField(_ raw: String) throws -> GetField {
        guard let field = GetField(rawValue: raw.lowercased()) else {
            throw ParseError(message: "Invalid --field '\(raw)'. Expected one of: username, password, totp, url, notes.")
        }
        return field
    }

    private static func parseGenerateOptions(_ args: [String]) throws -> GenerateOptions {
        var opts = GenerateOptions()
        var idx = 0
        while idx < args.count {
            let a = args[idx]
            if a == "--passphrase" {
                opts.passphrase = true
                idx += 1
            } else if a == "--length" {
                guard idx + 1 < args.count, let n = Int(args[idx + 1]) else {
                    throw ParseError(message: "Invalid or missing integer for --length.")
                }
                opts.length = n
                idx += 2
            } else if a.hasPrefix("--length=") {
                guard let n = Int(String(a.dropFirst("--length=".count))) else {
                    throw ParseError(message: "Invalid integer for --length.")
                }
                opts.length = n
                idx += 1
            } else if a == "--words" {
                guard idx + 1 < args.count, let n = Int(args[idx + 1]) else {
                    throw ParseError(message: "Invalid or missing integer for --words.")
                }
                opts.words = n
                idx += 2
            } else if a.hasPrefix("--words=") {
                guard let n = Int(String(a.dropFirst("--words=".count))) else {
                    throw ParseError(message: "Invalid integer for --words.")
                }
                opts.words = n
                idx += 1
            } else if a == "--separator" {
                guard idx + 1 < args.count else {
                    throw ParseError(message: "Missing value for --separator.")
                }
                opts.separator = args[idx + 1]
                idx += 2
            } else if a.hasPrefix("--separator=") {
                opts.separator = String(a.dropFirst("--separator=".count))
                idx += 1
            } else if a == "--capitalize" {
                opts.capitalize = true
                idx += 1
            } else if a == "--include-digit" {
                opts.includeDigit = true
                idx += 1
            } else if a == "--no-symbols" {
                opts.includeSymbols = false
                idx += 1
            } else if a == "--exclude-ambiguous" {
                opts.excludeAmbiguous = true
                idx += 1
            } else {
                throw ParseError(message: "Unknown option '\(a)' for generate.")
            }
        }

        if opts.passphrase && opts.length != nil {
            throw ParseError(message: "--length cannot be combined with --passphrase; use --words instead.")
        }
        if !opts.passphrase && opts.words != nil {
            throw ParseError(message: "--words requires --passphrase.")
        }
        if let length = opts.length, !(4...256).contains(length) {
            throw ParseError(message: "--length must be between 4 and 256.")
        }
        if let words = opts.words, !(1...32).contains(words) {
            throw ParseError(message: "--words must be between 1 and 32.")
        }
        return opts
    }

    private static func parseScanCommand(_ args: [String]) throws -> ScanCommand {
        var cmd = ScanCommand()
        var positional: [String] = []
        var idx = 0
        while idx < args.count {
            let a = args[idx]
            if a == "--max-depth" {
                guard idx + 1 < args.count, let n = Int(args[idx + 1]), n >= 0 else {
                    throw ParseError(message: "Invalid or missing non-negative integer for --max-depth.")
                }
                cmd.options.maxDepth = n
                idx += 2
            } else if a.hasPrefix("--max-depth=") {
                guard let n = Int(String(a.dropFirst("--max-depth=".count))), n >= 0 else {
                    throw ParseError(message: "Invalid non-negative integer for --max-depth.")
                }
                cmd.options.maxDepth = n
                idx += 1
            } else if a == "--max-files" {
                guard idx + 1 < args.count, let n = Int(args[idx + 1]), n >= 0 else {
                    throw ParseError(message: "Invalid or missing non-negative integer for --max-files.")
                }
                cmd.options.maxFilesScanned = n
                idx += 2
            } else if a.hasPrefix("--max-files=") {
                guard let n = Int(String(a.dropFirst("--max-files=".count))), n >= 0 else {
                    throw ParseError(message: "Invalid non-negative integer for --max-files.")
                }
                cmd.options.maxFilesScanned = n
                idx += 1
            } else if a == "--max-file-size" {
                guard idx + 1 < args.count, let n = Int(args[idx + 1]), n >= 0 else {
                    throw ParseError(message: "Invalid or missing non-negative integer for --max-file-size.")
                }
                cmd.options.maxFileSizeBytes = n
                idx += 2
            } else if a.hasPrefix("--max-file-size=") {
                guard let n = Int(String(a.dropFirst("--max-file-size=".count))), n >= 0 else {
                    throw ParseError(message: "Invalid non-negative integer for --max-file-size.")
                }
                cmd.options.maxFileSizeBytes = n
                idx += 1
            } else if a.hasPrefix("-") {
                throw ParseError(message: "Unknown option '\(a)' for scan.")
            } else {
                positional.append(a)
                idx += 1
            }
        }
        guard positional.count <= 1 else {
            throw ParseError(message: "Usage: vaultkeep scan [path]")
        }
        cmd.path = positional.first
        return cmd
    }

    // MARK: - Vault Unlock (Read-Only)

    private static func resolvedVaultPath(_ explicit: String?, fallback: String) -> String {
        let raw = explicit ?? fallback
        return (raw as NSString).expandingTildeInPath
    }

    private static func withUnlockedVault(
        path: String,
        useStdin: Bool,
        loadVaultData: VaultDataLoader,
        readPassword: PasswordProvider,
        body: (UnlockedVault) -> CLIResult
    ) -> CLIResult {
        let data: Data
        do {
            data = try loadVaultData(path)
        } catch {
            return CLIResult(exitCode: 1, stderr: "Error: Failed to read vault at '\(path)': \(error.localizedDescription)")
        }

        let password: String
        do {
            password = try readPassword(useStdin)
        } catch {
            return CLIResult(exitCode: 1, stderr: "Error: \(error.localizedDescription)")
        }

        let vault: UnlockedVault
        do {
            vault = try UnlockedVault.open(data, password: password)
        } catch VaultError.wrongPasswordOrCorrupted {
            return CLIResult(exitCode: 1, stderr: "Error: Wrong master password or corrupted vault file.")
        } catch VaultError.unsupportedFormat(let version) {
            return CLIResult(exitCode: 1, stderr: "Error: Unsupported vault format version \(version).")
        } catch VaultError.unsupportedKDF {
            return CLIResult(exitCode: 1, stderr: "Error: Vault KDF parameters exceed safety bounds.")
        } catch {
            return CLIResult(exitCode: 1, stderr: "Error: Unable to unlock vault: \(error.localizedDescription)")
        }

        return body(vault)
    }

    // MARK: - Search & Resolution

    private static func searchCredentials(in vault: UnlockedVault, query: String) -> [Credential] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return vault.credentials }
        let needle = trimmed.lowercased()
        let querySite = URLMatcher.site(trimmed)

        return vault.credentials.filter { cred in
            if cred.id.uuidString.lowercased() == needle { return true }
            if cred.title.value.lowercased().contains(needle) { return true }
            if cred.username.value.lowercased().contains(needle) { return true }
            if cred.urls.value.contains(where: { $0.lowercased().contains(needle) }) { return true }
            if cred.tags.value.contains(where: { $0.lowercased().contains(needle) }) { return true }
            if let querySite,
               cred.urls.value.contains(where: { URLMatcher.match(saved: $0, requested: querySite.origin) != nil }) {
                return true
            }
            return false
        }
    }

    private enum Resolution {
        case single(Credential)
        case none
        case ambiguous([Credential])
    }

    private static func resolveSingleCredential(in vault: UnlockedVault, query: String) -> Resolution {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let uuid = UUID(uuidString: trimmed), let exact = vault[uuid] {
            return .single(exact)
        }
        let matches = searchCredentials(in: vault, query: trimmed)
        switch matches.count {
        case 0: return .none
        case 1: return .single(matches[0])
        default: return .ambiguous(matches)
        }
    }

    private static func ambiguousErrorResult(query: String, matches: [Credential]) -> CLIResult {
        var lines = ["Error: Ambiguous query '\(query)' matched \(matches.count) credentials. Specify a unique title or UUID:"]
        for match in matches {
            let label = match.title.value.isEmpty ? "(untitled)" : match.title.value
            lines.append("  \(match.id.uuidString)  \(label)")
        }
        return CLIResult(exitCode: 2, stderr: lines.joined(separator: "\n"))
    }

    // MARK: - Command Executors

    private struct StatusOutput: Encodable {
        var vaultPath: String
        var vaultID: String
        var credentialCount: Int
        var totpCount: Int
        var favoriteCount: Int
        var sequence: UInt64
    }

    private static func executeStatus(vault: UnlockedVault, vaultPath: String, asJSON: Bool) -> CLIResult {
        let live = vault.credentials
        let totpCount = live.filter { !$0.totpSecret.value.isEmpty && TOTP($0.totpSecret.value) != nil }.count
        let favoriteCount = live.filter { $0.favorite.value }.count
        let output = StatusOutput(
            vaultPath: vaultPath,
            vaultID: vault.vaultID.uuidString,
            credentialCount: live.count,
            totpCount: totpCount,
            favoriteCount: favoriteCount,
            sequence: vault.sequence
        )
        if asJSON {
            return encodeJSON(output)
        }
        let lines = [
            "Vault:       \(output.vaultPath)",
            "Vault ID:    \(output.vaultID)",
            "Credentials: \(output.credentialCount)",
            "TOTP Items:  \(output.totpCount)",
            "Favorites:   \(output.favoriteCount)",
            "Sequence:    \(output.sequence)",
        ]
        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n"))
    }

    private struct ListItemOutput: Encodable {
        var id: String
        var title: String
        var username: String
        var urls: [String]
        var tags: [String]
        var favorite: Bool
        var hasTOTP: Bool
        var password: String
        var totpSecret: String
    }

    private static func executeList(credentials: [Credential], asJSON: Bool) -> CLIResult {
        let items = credentials.map { cred in
            ListItemOutput(
                id: cred.id.uuidString,
                title: cred.title.value,
                username: cred.username.value,
                urls: cred.urls.value,
                tags: cred.tags.value,
                favorite: cred.favorite.value,
                hasTOTP: !cred.totpSecret.value.isEmpty && TOTP(cred.totpSecret.value) != nil,
                password: cred.password.value.isEmpty ? "" : redactedValue,
                totpSecret: cred.totpSecret.value.isEmpty ? "" : redactedValue
            )
        }
        if asJSON {
            return encodeJSON(items)
        }
        if items.isEmpty {
            return CLIResult(exitCode: 0, stdout: "No credentials found.")
        }
        let lines = items.map { item -> String in
            let title = item.title.isEmpty ? "(untitled)" : item.title
            let user = item.username.isEmpty ? "-" : item.username
            let url = item.urls.first ?? "-"
            let secret = item.password.isEmpty ? "-" : redactedValue
            let totpTag = item.hasTOTP ? " [TOTP]" : ""
            return "\(item.id)  \(title)  <\(user)>  \(url)  password:\(secret)\(totpTag)"
        }
        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n"))
    }

    private struct GetCustomFieldOutput: Encodable {
        var name: String
        var value: String
        var isSecret: Bool
    }

    private struct GetOutput: Encodable {
        var id: String
        var title: String
        var username: String
        var password: String
        var urls: [String]
        var notes: String
        var tags: [String]
        var favorite: Bool
        var totpSecret: String
        var totpCode: String?
        var totpRemainingSeconds: Int?
        var customFields: [GetCustomFieldOutput]
    }

    private struct FieldValueOutput: Encodable {
        var field: String
        var value: String
    }

    private struct TOTPOutput: Encodable {
        var id: String
        var title: String
        var code: String
        var remainingSeconds: Int
        var period: Int
    }

    private static func executeGet(
        vault: UnlockedVault,
        query: String,
        reveal: Bool,
        field: GetField?,
        now: Date,
        asJSON: Bool
    ) -> CLIResult {
        let cred: Credential
        switch resolveSingleCredential(in: vault, query: query) {
        case .none:
            return CLIResult(exitCode: 1, stderr: "Error: No credential matching '\(query)'.")
        case .ambiguous(let matches):
            return ambiguousErrorResult(query: query, matches: matches)
        case .single(let matched):
            cred = matched
        }

        if let field {
            switch field {
            case .username:
                return asJSON
                    ? encodeJSON(FieldValueOutput(field: field.rawValue, value: cred.username.value))
                    : CLIResult(exitCode: 0, stdout: cred.username.value)
            case .password:
                return asJSON
                    ? encodeJSON(FieldValueOutput(field: field.rawValue, value: cred.password.value))
                    : CLIResult(exitCode: 0, stdout: cred.password.value)
            case .url:
                let url = cred.urls.value.first ?? ""
                return asJSON
                    ? encodeJSON(FieldValueOutput(field: field.rawValue, value: url))
                    : CLIResult(exitCode: 0, stdout: url)
            case .notes:
                return asJSON
                    ? encodeJSON(FieldValueOutput(field: field.rawValue, value: cred.notes.value))
                    : CLIResult(exitCode: 0, stdout: cred.notes.value)
            case .totp:
                return formatTOTP(for: cred, now: now, asJSON: asJSON)
            }
        }

        let parsedTOTP = cred.totpSecret.value.isEmpty ? nil : TOTP(cred.totpSecret.value)
        let passwordDisplay = cred.password.value.isEmpty ? "" : (reveal ? cred.password.value : redactedValue)
        let totpSecretDisplay = cred.totpSecret.value.isEmpty ? "" : (reveal ? cred.totpSecret.value : redactedValue)
        let totpCode = reveal ? parsedTOTP?.code(at: now) : nil
        let totpRemaining = reveal ? parsedTOTP?.remaining(at: now) : nil
        let fields = cred.customFields.value.map { cf in
            GetCustomFieldOutput(
                name: cf.name,
                value: (cf.isSecret && !reveal) ? redactedValue : cf.value,
                isSecret: cf.isSecret
            )
        }

        let payload = GetOutput(
            id: cred.id.uuidString,
            title: cred.title.value,
            username: cred.username.value,
            password: passwordDisplay,
            urls: cred.urls.value,
            notes: cred.notes.value,
            tags: cred.tags.value,
            favorite: cred.favorite.value,
            totpSecret: totpSecretDisplay,
            totpCode: totpCode,
            totpRemainingSeconds: totpRemaining,
            customFields: fields
        )

        if asJSON {
            return encodeJSON(payload)
        }

        var lines: [String] = [
            "ID:       \(payload.id)",
            "Title:    \(payload.title)",
            "Username: \(payload.username)",
            "Password: \(payload.password)",
        ]
        if !payload.urls.isEmpty {
            lines.append("URLs:     \(payload.urls.joined(separator: ", "))")
        }
        if !payload.totpSecret.isEmpty {
            if let code = payload.totpCode, let rem = payload.totpRemainingSeconds {
                lines.append("TOTP:     \(code) (\(rem)s remaining)")
            } else {
                lines.append("TOTP:     \(redactedValue)")
            }
        }
        if !payload.tags.isEmpty {
            lines.append("Tags:     \(payload.tags.joined(separator: ", "))")
        }
        if !payload.notes.isEmpty {
            lines.append("Notes:    \(payload.notes)")
        }
        for cf in payload.customFields {
            lines.append("Field[\(cf.name)]: \(cf.value)")
        }
        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n"))
    }

    private static func executeTOTP(vault: UnlockedVault, query: String, now: Date, asJSON: Bool) -> CLIResult {
        switch resolveSingleCredential(in: vault, query: query) {
        case .none:
            return CLIResult(exitCode: 1, stderr: "Error: No credential matching '\(query)'.")
        case .ambiguous(let matches):
            return ambiguousErrorResult(query: query, matches: matches)
        case .single(let cred):
            return formatTOTP(for: cred, now: now, asJSON: asJSON)
        }
    }

    private static func formatTOTP(for cred: Credential, now: Date, asJSON: Bool) -> CLIResult {
        guard !cred.totpSecret.value.isEmpty, let totp = TOTP(cred.totpSecret.value) else {
            return CLIResult(exitCode: 1, stderr: "Error: Credential '\(cred.title.value)' does not have a valid TOTP secret.")
        }
        let code = totp.code(at: now)
        let remaining = totp.remaining(at: now)
        if asJSON {
            return encodeJSON(TOTPOutput(
                id: cred.id.uuidString,
                title: cred.title.value,
                code: code,
                remainingSeconds: remaining,
                period: totp.period
            ))
        }
        return CLIResult(exitCode: 0, stdout: code)
    }

    private struct GenerateOutput: Encodable {
        var kind: String
        var value: String
    }

    private static func executeGenerate(_ opts: GenerateOptions, asJSON: Bool) -> CLIResult {
        do {
            let generated: String
            let kind: String
            if opts.passphrase {
                let passphraseOpts = PassphraseOptions(
                    wordCount: opts.words ?? 6,
                    separator: opts.separator,
                    capitalize: opts.capitalize,
                    includeDigit: opts.includeDigit
                )
                generated = try PasswordGenerator.passphrase(passphraseOpts)
                kind = "passphrase"
            } else {
                let passwordOpts = PasswordOptions(
                    length: opts.length ?? 20,
                    lowercase: true,
                    uppercase: true,
                    digits: true,
                    symbols: opts.includeSymbols,
                    excludeAmbiguous: opts.excludeAmbiguous
                )
                generated = try PasswordGenerator.password(passwordOpts)
                kind = "password"
            }
            if asJSON {
                return encodeJSON(GenerateOutput(kind: kind, value: generated))
            }
            return CLIResult(exitCode: 0, stdout: generated)
        } catch {
            return CLIResult(exitCode: 1, stderr: "Error: Failed to generate secret: \(error)")
        }
    }

    private static func executeScan(_ cmd: ScanCommand, currentDirectory: String, asJSON: Bool) -> CLIResult {
        let targetPath = cmd.path ?? currentDirectory
        let scanner = LocalSecretScanner(options: cmd.options)
        let report: LocalSecretScanner.ScanReport
        do {
            report = try scanner.scan(path: targetPath)
        } catch LocalSecretScanner.ScanError.pathNotFound(let missing) {
            return CLIResult(exitCode: 1, stderr: "Error: Path not found: '\(missing)'.")
        } catch LocalSecretScanner.ScanError.unsupportedFileType(let unsupported) {
            return CLIResult(exitCode: 1, stderr: "Error: Unsupported file type at '\(unsupported)'.")
        } catch {
            return CLIResult(exitCode: 1, stderr: "Error: Scan failed: \(error.localizedDescription)")
        }

        if asJSON {
            return encodeJSON(report)
        }

        var lines: [String] = []
        if report.findings.isEmpty {
            lines.append("No plaintext .env secrets or unencrypted SSH keys found.")
        } else {
            for finding in report.findings {
                let lineSuffix = finding.line.map { ":\($0)" } ?? ""
                let keySuffix = finding.keyName.map { " [\($0)]" } ?? ""
                lines.append("[\(finding.kind.rawValue)] \(finding.path)\(lineSuffix)\(keySuffix) — \(finding.detail)")
            }
        }
        lines.append("Scanned \(report.filesScanned) file(s); \(report.findings.count) finding(s); \(report.skippedSymlinks) symlink(s) skipped; \(report.skippedOversizedFiles) oversized file(s) skipped.")
        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n"))
    }

    // MARK: - JSON Encoding

    private static func encodeJSON<T: Encodable>(_ value: T) -> CLIResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(value)
            return CLIResult(exitCode: 0, stdout: String(decoding: data, as: UTF8.self))
        } catch {
            return CLIResult(exitCode: 1, stderr: "Error: Failed to encode JSON output: \(error.localizedDescription)")
        }
    }
}
