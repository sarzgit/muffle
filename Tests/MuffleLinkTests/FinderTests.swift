import MuffleWire
import Testing

@Suite("Model profiles")
struct ProfileSelectionTests {
    @Test("Each reported model string picks its own profile")
    func profilesByModel() {
        #expect(DeviceProfile.profile(forModel: "WH-1000XM6") == .wh1000xm6)
        #expect(DeviceProfile.profile(forModel: "WH-1000XM5") == .wh1000xm5)
        #expect(DeviceProfile.profile(forModel: "WF-1000XM5") == .wf1000xm5)
        #expect(DeviceProfile.profile(forModel: "wh-1000xm6") == .wh1000xm6)
        #expect(DeviceProfile.profile(forModel: " WH-1000XM6 ") == .wh1000xm6)
    }

    @Test("Models without a profile are only identified, never controlled")
    func unknownModels() {
        for model in ["WF-1000XM4", "WF-1000XM6", "WH-1000XM4", "LinkBuds S", "ULT WEAR", "WH-CH720N", "",
                      "WH-1000XM50", "XWH-1000XM5", "WH-1000XM6C", "WH-1000XM6 X"] {
            #expect(DeviceProfile.profile(forModel: model) == nil, "\(model)")
        }
    }
}
