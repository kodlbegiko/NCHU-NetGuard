import Darwin
import Foundation

/// Reads 64-bit per-interface byte counters from macOS `sysctl(NET_RT_IFLIST2)` (`if_msghdr2`).
/// Avoids the 4 GiB 32-bit wraparound limitation of `getifaddrs`'s `if_data`.
public enum SystemInterfaceReader {
    public static func readAll(
        now: Date = Date(),
        monotonicSeconds: Double = ProcessInfo.processInfo.systemUptime
    ) -> [RawInterfaceSample] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length: Int = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else {
            return []
        }

        // Allocate extra headroom (+25% + 4 KiB) to avoid ENOMEM race if an interface is hotplugged between calls
        let allocSize = length + (length / 4) + 4096
        var buffer = [UInt8](repeating: 0, count: allocSize)
        var actualLength = allocSize
        guard sysctl(&mib, UInt32(mib.count), &buffer, &actualLength, nil, 0) == 0,
              actualLength > 0, actualLength <= buffer.count else {
            return []
        }

        var samples: [RawInterfaceSample] = []
        buffer.withUnsafeBytes { rawBuf in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= actualLength {
                // Use loadUnaligned for strict Swift 6 alignment safety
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
