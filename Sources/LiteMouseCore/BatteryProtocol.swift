import Foundation

public struct BatteryReading: Equatable, Sendable {
    public var percent: Int
    public var isCharging: Bool

    public init(percent: Int, isCharging: Bool = false) {
        self.percent = max(0, min(100, percent))
        self.isCharging = isCharging
    }

    public var formattedMenuText: String {
        if isCharging {
            return "⚡ \(percent)%"
        }
        return "\(percent)%"
    }

    public var formattedCompactText: String {
        return "\(percent)%"
    }
}

public enum BatteryProtocolParser {
    /// Linux kernel `drivers/hid/hid-logitech-hidpp.c` `hidpp20_map_battery_capacity` (0x1001 Battery Voltage)
    private static let logitech1001Voltages: [Int] = [
        4186, 4156, 4143, 4133, 4122, 4113, 4103, 4094, 4086, 4075,
        4067, 4059, 4051, 4043, 4035, 4027, 4019, 4011, 4003, 3997,
        3989, 3983, 3976, 3969, 3961, 3955, 3949, 3942, 3935, 3929,
        3922, 3916, 3909, 3902, 3896, 3890, 3883, 3877, 3870, 3865,
        3859, 3853, 3848, 3842, 3837, 3833, 3828, 3824, 3819, 3815,
        3811, 3808, 3804, 3800, 3797, 3793, 3790, 3787, 3784, 3781,
        3778, 3775, 3772, 3770, 3767, 3764, 3762, 3759, 3757, 3754,
        3751, 3748, 3744, 3741, 3737, 3734, 3730, 3726, 3724, 3720,
        3717, 3714, 3710, 3706, 3702, 3697, 3693, 3688, 3683, 3677,
        3671, 3666, 3662, 3658, 3654, 3646, 3633, 3612, 3579, 3537,
    ]

    /// Linux kernel `drivers/hid/hid-logitech-hidpp.c` `hidpp20_map_adc_measurement_1f20_capacity` (0x1F20 ADC)
    private static let logitech1F20Voltages: [Int] = [
        4030, 4024, 4018, 4011, 4003, 3994, 3985, 3975, 3963, 3951,
        3937, 3922, 3907, 3893, 3880, 3868, 3857, 3846, 3837, 3828,
        3820, 3812, 3805, 3798, 3791, 3785, 3779, 3773, 3768, 3762,
        3757, 3752, 3747, 3742, 3738, 3733, 3729, 3724, 3720, 3716,
        3712, 3708, 3704, 3700, 3696, 3692, 3688, 3685, 3681, 3677,
        3674, 3670, 3667, 3663, 3660, 3657, 3653, 3650, 3646, 3643,
        3640, 3637, 3633, 3630, 3627, 3624, 3620, 3617, 3614, 3611,
        3608, 3604, 3601, 3598, 3595, 3592, 3589, 3585, 3582, 3579,
        3576, 3573, 3569, 3566, 3563, 3560, 3556, 3553, 3550, 3546,
        3543, 3539, 3536, 3532, 3529, 3525, 3499, 3466, 3433, 3399,
    ]

    public static func mapLogitech1001VoltageToPercent(_ millivolts: Int) -> Int? {
        guard millivolts >= 3200, millivolts < 5000 else { return nil }
        for (idx, threshold) in logitech1001Voltages.enumerated() where millivolts >= threshold {
            return 100 - idx
        }
        return 0
    }

    public static func mapLogitech1F20VoltageToPercent(_ millivolts: Int) -> Int? {
        guard millivolts >= 3100, millivolts < 5000 else { return nil }
        for (idx, threshold) in logitech1F20Voltages.enumerated() where millivolts >= threshold {
            return 100 - idx
        }
        return 0
    }

    /// HID++ 2.0 `0x1004` Unified Battery `getStatus` response payload (`params[0...2]`)
    public static func parseLogitech1004(params: [UInt8]) -> BatteryReading? {
        guard params.count >= 3 else { return nil }
        let soc = Int(params[0])
        guard (1...100).contains(soc) else { return nil }
        let chargingStatus = params[2]
        // 0 = discharging, 1 = recharging, 2 = almost full, 3 = full, 4 = slow recharge
        let isCharging = (1...4).contains(chargingStatus)
        let pct = (chargingStatus == 3) ? 100 : soc
        return BatteryReading(percent: pct, isCharging: isCharging)
    }

    /// HID++ 2.0 `0x1000` Battery Unified Level Status `getBatteryLevelStatus` response payload (`params[0...2]`)
    public static func parseLogitech1000(params: [UInt8]) -> BatteryReading? {
        guard params.count >= 3 else { return nil }
        let level = Int(params[0])
        guard (1...100).contains(level) else { return nil }
        let status = params[2]
        // 0 = discharging, 1 = recharging, 2 = charge in final stage, 3 = charge complete, 4 = recharging below optimal
        let isCharging = (1...4).contains(status)
        let pct = (status == 3) ? 100 : level
        return BatteryReading(percent: pct, isCharging: isCharging)
    }

    /// HID++ 2.0 `0x1001` Battery Voltage `getBatteryVoltage` response payload (`params[0...2]`)
    public static func parseLogitech1001(params: [UInt8]) -> BatteryReading? {
        guard params.count >= 3 else { return nil }
        let mv = (Int(params[0]) << 8) | Int(params[1])
        let flags = params[2]
        let externalPower = (flags & 0x80) != 0
        let chargeSubstate = flags & 0x07
        if externalPower && chargeSubstate == 1 {
            return BatteryReading(percent: 100, isCharging: true)
        }
        guard let pct = mapLogitech1001VoltageToPercent(mv) else { return nil }
        let isCharging = externalPower && (chargeSubstate == 0 || chargeSubstate == 2)
        return BatteryReading(percent: pct, isCharging: isCharging)
    }

    /// HID++ 2.0 `0x1F20` ADC Measurement `getAdcMeasurement` response payload (`params[0...2]`)
    public static func parseLogitech1F20(params: [UInt8]) -> BatteryReading? {
        guard params.count >= 3 else { return nil }
        let flags = params[2]
        // Bit 0 indicates wireless device power/online
        guard (flags & 0x01) != 0 else { return nil }
        let mv = (Int(params[0]) << 8) | Int(params[1])
        let isCharging = (flags & 0x06) != 0
        if (flags & 0x04) != 0 {
            return BatteryReading(percent: 100, isCharging: true)
        }
        guard let pct = mapLogitech1F20VoltageToPercent(mv) else { return nil }
        return BatteryReading(percent: pct, isCharging: isCharging)
    }

    /// Compx 2.4G Wireless Receiver (`0x3554:0xFA09`, `UsagePage 0xFF02`, Report ID `0x13`) 20-byte request frame.
    public static func makeCompxBatteryRequest() -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: 20)
        packet[0] = 0x13
        packet[1] = 0x4A
        packet[19] = packet[0..<19].reduce(UInt8(0), &+)
        return packet
    }

    /// Validates and decodes Compx 20-byte `0x13` battery response, rejecting echoes and async status frames.
    public static func parseCompxBatteryResponse(_ bytes: [UInt8]) -> BatteryReading? {
        guard bytes.count >= 20 else { return nil }
        guard bytes[0] == 0x13, (bytes[1] & 0x7F) == 0x4A else { return nil }
        // Reject echo frames (`bytes[2] == 0`) and invalid/sleeping 0% placeholders
        guard bytes[2] != 0 else { return nil }
        let expectedSum = bytes[0..<19].reduce(UInt8(0), &+)
        guard expectedSum == bytes[19] else { return nil }
        let level = Int(bytes[5])
        guard (1...100).contains(level) else { return nil }
        let isCharging = (bytes[6] & 0x10) != 0
        return BatteryReading(percent: level, isCharging: isCharging)
    }
}
