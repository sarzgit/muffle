import MuffleApp

@main
@MainActor
enum MuffleAppEntry {
    static func main() {
        MuffleMain.run()
    }
}
