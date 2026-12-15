/// Words for the device Mail runs on, so text shared by the Mac and iPhone apps names the right one.
/// On the Mac every phrase is the Mac wording that was always shown.
public enum DeviceWording {
    #if os(macOS)
    public static let device = "Mac"
    public static let thisDevice = "this Mac"
    public static let yourDevice = "your Mac"
    public static let yourDevices = "your Macs"
    public static let yourOtherDevices = "your other Mac"
    #else
    public static let device = "iPhone"
    public static let thisDevice = "this iPhone"
    public static let yourDevice = "your iPhone"
    public static let yourDevices = "your devices"
    public static let yourOtherDevices = "your other devices"
    #endif
}
