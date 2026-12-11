import AppKit
import IOKit.ps

// Pulso de la máquina: CPU, memoria y batería muestreados cada 2s. Ghost lo
// lleva puesto encima (aura y nerviosismo), así que es información periférica:
// no hay que mirar ningún número, se ve de reojo si el Mac está ahogado.
final class SystemPulse {
    static let shared = SystemPulse()

    struct Sample {
        var cpu: Double = 0          // 0...1 de uso total
        var memory: Double = 0       // 0...1 de presión (usada + comprimida)
        var battery: Double = 1      // 0...1 de carga, 1 si no hay batería
        var charging = true
        var hasBattery = false
    }

    private(set) var sample = Sample()
    static let changed = Notification.Name("GhostPulseChanged")

    private var timer: Timer?
    private var lastTicks: (user: UInt32, sys: UInt32, idle: UInt32, nice: UInt32)?

    private init() {}

    func start() {
        guard timer == nil else { return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Estado de un vistazo: nil = todo tranquilo, si no color + motivo.
    var warning: (color: NSColor, text: String)? {
        if sample.hasBattery, !sample.charging, sample.battery < 0.12 {
            return (Theme.errorLED, String(format: L.t("pulse.battery"), Int(sample.battery * 100)))
        }
        if sample.cpu > 0.85 { return (Theme.errorLED, String(format: L.t("pulse.cpu"), Int(sample.cpu * 100))) }
        if sample.memory > 0.88 { return (Theme.askLED, String(format: L.t("pulse.ram"), Int(sample.memory * 100))) }
        if sample.cpu > 0.6 { return (Theme.warnLED, String(format: L.t("pulse.cpu"), Int(sample.cpu * 100))) }
        return nil
    }

    /// Nerviosismo 0...1 que se le pasa al sprite.
    var agitation: CGFloat {
        CGFloat(max(0, min(1, (sample.cpu - 0.55) / 0.4)))
    }

    private func tick() {
        var s = Sample()
        s.cpu = readCPU() ?? sample.cpu
        s.memory = readMemory() ?? sample.memory
        let bat = readBattery()
        s.battery = bat.level
        s.charging = bat.charging
        s.hasBattery = bat.present
        sample = s
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    // MARK: - Lecturas

    private func readCPU() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = info.cpu_ticks.0, sys = info.cpu_ticks.1
        let idle = info.cpu_ticks.2, nice = info.cpu_ticks.3
        defer { lastTicks = (user, sys, idle, nice) }
        guard let prev = lastTicks else { return nil }
        let dUser = Double(user &- prev.user), dSys = Double(sys &- prev.sys)
        let dIdle = Double(idle &- prev.idle), dNice = Double(nice &- prev.nice)
        let total = dUser + dSys + dIdle + dNice
        guard total > 0 else { return nil }
        return (dUser + dSys + dNice) / total
    }

    private func readMemory() -> Double? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard total > 0 else { return nil }
        let page = Double(vm_kernel_page_size)
        // presión real: lo cableado, lo activo y lo comprimido (lo inactivo y
        // la caché de ficheros el sistema los recupera sin sudar)
        let used = (Double(stats.wire_count) + Double(stats.active_count)
                    + Double(stats.compressor_page_count)) * page
        return max(0, min(1, used / total))
    }

    private func readBattery() -> (level: Double, charging: Bool, present: Bool) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return (1, true, false)
        }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  let capacity = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            let state = desc[kIOPSPowerSourceStateKey] as? String
            let charging = state != kIOPSBatteryPowerValue
            return (Double(capacity) / Double(max), charging, true)
        }
        return (1, true, false)
    }
}
