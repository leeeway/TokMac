import Foundation

public struct DownloadTimeout {
    public enum Phase {
        case extracting
        case connecting
        case transferring

        fileprivate var interval: TimeInterval {
            self == .extracting ? 15 : 30
        }

        public var message: String {
            switch self {
            case .extracting: return "获取视频地址超时，请重试"
            case .connecting: return "连接视频服务器超时，请重试"
            case .transferring: return "连续 30 秒没有收到视频数据，请重试"
            }
        }
    }

    public private(set) var phase: Phase?
    public private(set) var deadline: TimeInterval?
    private var receivedBytes: Int64 = 0

    public init() {}

    public mutating func begin(_ phase: Phase, at uptime: TimeInterval) {
        self.phase = phase
        deadline = uptime + phase.interval
        receivedBytes = 0
    }

    public mutating func recordBytes(_ count: Int64, at uptime: TimeInterval) {
        guard phase == .transferring, count > receivedBytes else { return }
        receivedBytes = count
        deadline = uptime + Phase.transferring.interval
    }

    public mutating func stop() {
        phase = nil
        deadline = nil
    }
}
