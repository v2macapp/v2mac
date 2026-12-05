import SwiftUI
import V2MacCore

struct SubscriptionSettings: View {
    @AppStorage("autoUpdateSubscriptions") private var auto = true
    @AppStorage("subscriptionUpdateViaProxy") private var viaProxy = false
    @AppStorage("defaultIntervalHours") private var hours = 12
    @AppStorage("userAgent") private var userAgent = ""
    @AppStorage("sendDeviceID") private var sendDeviceID = false
    @AppStorage("subscriptionDNS") private var subscriptionDNS = ""
    @AppStorage("deviceID") private var deviceID = ""
    @AppStorage("latencyURL") private var url = "https://www.wikipedia.org"
    @AppStorage("latencyTimeout") private var timeout = 8.0
    @AppStorage("latencyConcurrency") private var concurrency = 32
    @AppStorage("speedTestURL") private var speedURL = Prefs.defaultSpeedURL

    var body: some View {
        Form {
            Section {
                Toggle("Auto-update subscriptions", isOn: $auto)
                Picker("Auto-update route", selection: $viaProxy) {
                    Text("Without proxy").tag(false)
                    Text("Via proxy").tag(true)
                }
                .disabled(!auto)
                Stepper("Default interval: \(hours) h", value: $hours, in: 1...168)
                    .disabled(!auto)
                TextField("User-Agent", text: $userAgent, prompt: Text("v2mac/\(Prefs.appVersion)"))
                HStack {
                    TextField("DNS over HTTPS", text: $subscriptionDNS, prompt: Text("System DNS"))
                    Menu("Presets") {
                        ForEach(SubscriptionDNS.presets, id: \.self) { preset in Button(preset) { subscriptionDNS = preset } }
                        Divider()
                        Button("System DNS") { subscriptionDNS = "" }
                    }
                    .fixedSize()
                }
                .flashTarget("subscriptionDNS")
                if !subscriptionDNS.trimmingCharacters(in: .whitespaces).isEmpty, SubscriptionDNS.url(subscriptionDNS) == nil {
                    Text("Enter an https:// address, such as \(SubscriptionDNS.presets[0]). Until then the system's DNS is used.")
                        .font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Subscriptions")
            } footer: {
                Text("The default interval is used when the provider doesn't send one. DNS over HTTPS resolves the addresses of subscriptions, updates, region packs and rule sets privately, so the local network cannot see or change them.")
            }
            .onChange(of: subscriptionDNS) { OwnDNS.apply() }

            Section {
                Toggle("Send device ID (HWID)", isOn: $sendDeviceID)
                LabeledContent("Device ID") {
                    HStack {
                        Text(deviceID).textSelection(.enabled).foregroundStyle(.secondary)
                        Button("New ID") { deviceID = Prefs.newDeviceID() }
                    }
                }
                .disabled(!sendDeviceID)
            } footer: {
                Text("Some providers limit how many devices can use a subscription and refuse apps that don't identify the device. When this is on, subscription updates send this ID with the macOS version and Mac model. V2Mac makes the ID at random; it is not taken from the hardware. A new ID counts as a new device.")
            }
            .onAppear { if deviceID.isEmpty { deviceID = Prefs.deviceID } }

            Section {
                TextField("Test URL", text: $url)
                Stepper("Timeout: \(Int(timeout)) s", value: $timeout, in: 2...30, step: 1)
                Stepper("Concurrency: \(concurrency)", value: $concurrency, in: 1...32)
                TextField("Speed test file", text: $speedURL)
            } header: {
                Text("Server testing")
            } footer: {
                Text("The speed test downloads a large file through each server. It stops as soon as the speed levels off, so the whole file is never fetched.")
            }
            ResetSettingsSection(tab: .servers)
        }
        .formStyle(.grouped)
    }
}
