// Sends one command to a running update-rehearsal copy (rehearsal builds only listen):
//   rehearsal-command <state|openSettings|closeWindows|click>
import Foundation

let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write(Data("usage: rehearsal-command <command>\n".utf8))
    exit(2)
}
DistributedNotificationCenter.default().postNotificationName(Notification.Name("com.zenalabs.SkydiveVoice.UpdateRehearsal.command"),
                                                             object: args[1], userInfo: nil, deliverImmediately: true)
RunLoop.current.run(until: Date().addingTimeInterval(0.1))
