import Foundation

if CommandLine.arguments.contains("--dump") {
    DumpCommand.run()
    exit(0)
}
if CommandLine.arguments.contains("--link-status") {
    LinkStatusCommand.run(listAll: CommandLine.arguments.contains("--all"))
    exit(0)
}
DefubarApp.main()
