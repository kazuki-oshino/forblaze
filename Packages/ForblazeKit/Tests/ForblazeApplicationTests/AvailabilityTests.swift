import Testing
import ForblazeApplication
struct AvailabilityTests {
    @Test func nanoRequiresItsOwnModelWithoutAppleSpeechPermission() {
        let granted:[PermissionKind:PermissionStatus]=[.inputMonitoring:.granted,.accessibility:.granted,.microphone:.granted,.speech:.denied]
        #expect(Availability(permissions:granted,model:.installed,eventTap:.available,speechEngine:.cohereNano).canStart)
        for status in [ModelStatus.missing,.downloading,.preparing,.failed] {
            let availability=Availability(permissions:granted,model:status,eventTap:.available,speechEngine:.cohereNano)
            #expect(availability.blockers == ["model"])
        }
        #expect(!Availability(permissions:granted,model:.installed,eventTap:.available).canStart)
    }
    @Test(arguments:[SpeechEngine.cohereFull,.cohereSpeechCPP,.cohereSpeechCPPNano])
    func hybridNeedsTheLocalModelAndApplePreviewPermission(engine:SpeechEngine) {
        var granted=Dictionary(uniqueKeysWithValues:PermissionKind.allCases.map {($0,PermissionStatus.granted)})
        #expect(Availability(permissions:granted,model:.installed,eventTap:.available,speechEngine:engine).canStart)
        #expect(Availability(permissions:granted,model:.missing,eventTap:.available,speechEngine:engine).blockers == ["model"])
        granted[.speech] = .denied
        #expect(Availability(permissions:granted,model:.installed,eventTap:.available,speechEngine:engine).blockers == ["speech"])
    }
    @Test func independentStatesAndModelPreparation() {
        let granted=Dictionary(uniqueKeysWithValues:PermissionKind.allCases.map{($0,PermissionStatus.granted)})
        #expect(!Availability().canStart)
        for kind in PermissionKind.allCases {
            for status in [PermissionStatus.unknown,.denied,.restricted] {
                var permissions=granted;permissions[kind]=status
                let a=Availability(permissions:permissions,model:.installed,eventTap:.available)
                #expect(!a.canStart && a.blockers.contains(kind.rawValue))
            }
        }
        #expect(Availability(permissions:granted,model:.missing,eventTap:.available).canStart)
        #expect(!Availability(permissions:granted,model:.unsupported,eventTap:.available).canStart)
        #expect(!Availability(permissions:granted,model:.installed,eventTap:.failed).canStart)
    }
}
