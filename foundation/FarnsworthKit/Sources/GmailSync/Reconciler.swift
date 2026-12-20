public enum Reconciler {
    public static func diff(local: Set<String>, server: Set<String>) -> (missing: Int, extra: Int) {
        (missing: server.subtracting(local).count, extra: local.subtracting(server).count)
    }
}
