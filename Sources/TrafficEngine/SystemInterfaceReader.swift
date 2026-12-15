import Darwin
import Foundation

/// Reads 64-bit per-interface byte counters from macOS `sysctl(NET_RT_IFLIST2)` (`if_msghdr2`).
/// Avoids the 4 GiB 32-bit wraparound limitation of `getifaddrs`'s `if_data`.
public enum SystemInterfaceReader {
    private final class BufferPool: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: [UInt8] = []

        func withBuffer(minSize: Int, _ body: (inout [UInt8]) -> [RawInterfaceSample]) -> [RawInterfaceSample] {
            lock.lock()
            defer { lock.unlock() }
            if buffer.count < minSize {
                buffer = [UInt8](repeating: 0, count: minSize)
            }
            return body(&buffer)
        }
    }

    private static let pool = BufferPool()

    public static func readAll(
        now: Date = Date(),
        monotonicSeconds: Double = ProcessInfo.processInfo.systemUptime
    ) -> [RawInterfaceSample] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length: Int = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else {
            return []
        }

        // Reuse locked buffer with +25% + 4 KiB headroom -> zero heap allocations on steady ticks + ENOMEM-safe
        let allocSize = length + (length / 4) + 4096
        return pool.withBuffer(minSize: allocSize) { buffer in
            var actualLength = buffer.count
            guard sysctl(&mib, UInt32(mib.count), &buffer, &actualLength, nil, 0) == 0,
                  actualLength > 0, actualLength <= buffer.count else {
                return []
            }

            var samples: [RawInterfaceSample] = []
            samples.reserveCapacity(16)
            buffer.withUnsafeBytes { rawBuf in
                var offset = 0
                while offset + MemoryLayout<if_msghdr>.size <= actualLength {
                    let hdr = rawBuf.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                    let msgLen = Int(hdr.ifm_msglen)
                    guard msgLen > 0, offset + msgLen <= actualLength else { break }

                    if Int32(hdr.ifm_type) == RTM_IFINFO2,
                       offset + MemoryLayout<if_msghdr2>.size <= actualLength {
                        let hdr2 = rawBuf.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                        let sdlOffset = offset + MemoryLayout<if_msghdr2>.size
                        if sdlOffset + MemoryLayout<sockaddr_dl>.size <= offset + msgLen {
                            let sdl = rawBuf.loadUnaligned(fromByteOffset: sdlOffset, as: sockaddr_dl.self)
                            let nameLen = Int(sdl.sdl_nlen)
                            if nameLen > 0, let dataRelOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) {
                                let nameDataOffset = sdlOffset + dataRelOffset
                                if nameDataOffset + nameLen <= offset + msgLen, let base = rawBuf.baseAddress {
                                    let nameBytes = UnsafeBufferPointer(
                                        start: base.advanced(by: nameDataOffset).assumingMemoryBound(to: UInt8.self),
                                        count: nameLen
                                    )
                                    if let ifaceName = String(bytes: nameBytes, encoding: .utf8), !ifaceName.isEmpty {
                                        samples.append(
                                            RawInterfaceSample(
                                                interfaceName: ifaceName,
                                                rawRxBytes: hdr2.ifm_data.ifi_ibytes,
                                                rawTxBytes: hdr2.ifm_data.ifi_obytes,
                                                capturedAt: now,
                                                monotonicSeconds: monotonicSeconds,
                                                is32BitCounter: false
                                            )
                                        )
                                    }
                                }
                            }
                        }
                    }
                    offset += msgLen
                }
            }
            return samples
        }
    }
}
