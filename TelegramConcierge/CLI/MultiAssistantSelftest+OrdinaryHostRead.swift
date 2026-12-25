import Foundation
import Dispatch

extension ProfileHarness {
    /// Exercise the launch store in memory, without adopting this process.
    func ordinaryHostReadSection() throws {
        guard only == "ordinary-host-read", root.lastPathComponent.hasPrefix("briglia-pst-"),
              exe.lastPathComponent == Self.exeName, exe.deletingLastPathComponent().path == root.path
        else { throw ExtrasRunner.Failure.invalid }

        typealias State = HostContext.State
        let lock = HostContext.LaunchLock()
        let store = HostContext.LaunchStore(lock: lock)
        func exact(_ launch: (state: State, hosted: Bool)?, _ expected: State, hosted: Bool) -> Bool {
            guard let (s, managed) = launch else { return false }
            return managed == hosted && s.adopted == expected.adopted && s.headless == expected.headless &&
                s.hostValue == expected.hostValue && s.nonce == expected.nonce && s.parent == expected.parent &&
                s.inherited == expected.inherited && s.supervised == expected.supervised &&
                s.instanceID == expected.instanceID && s.image == expected.image &&
                s.features == expected.features && s.maximum == expected.maximum
        }
        func canWrite() -> Bool {
            guard lock.tryWrite() else { return false }
            lock.unlock()
            return true
        }

        check("OHR01 an unadopted store has no directory launch",
              !store.isAdopted && !store.isHosted && store.directoryLaunch == nil)
        let otherID = S3Box<String>()
        let ready = DispatchSemaphore(value: 0)
        let start = DispatchSemaphore(value: 0)
        let initialized = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            ready.signal()
            start.wait()
            otherID.v = store.current().instanceID
            initialized.signal()
        }
        ready.wait()
        start.signal()
        let bare = store.current()
        initialized.wait()
        check("OHR02 first bare callers share one stable instance",
              HostContext.isInstanceID(bare.instanceID) && otherID.v == bare.instanceID &&
                  store.current().instanceID == bare.instanceID && bare.image == 1)
        check("OHR03 a bare instance does not adopt or publish a launch",
              !bare.adopted && !store.isAdopted && !store.isHosted && store.directoryLaunch == nil)

        let instance = String(repeating: "a", count: 32)
        let environment = [HostContext.hostKey: "mac-app/1", HostContext.nonceKey: "launch-one",
                           HostContext.instanceKey: instance, HostContext.imageKey: "41:3",
                           HostContext.featuresKey: "unified_updates,runner_v1,host_api_max=2,runner_parent=31.123.7"]
        var host = HostContext.read(environment: environment, pid: 41, headless: true)
        host.parent = HostPeer.Parent(pid: 31, seconds: 123, micros: 7)
        store.setForTesting(host)
        check("OHR04 the hosted launch retains its image, features and parent",
              store.isAdopted && store.isHosted && host.instanceID == instance && host.image == 3 &&
                  host.maximum == 2 && host.features.contains("runner_v1") && exact(store.directoryLaunch, host, hosted: true))
        check("OHR05 a writer can enter after a directory read", canWrite())

        // The worker holds each mode until the probes on this thread finish.
        // No queued writer can affect the shared phase.
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            lock.read()
            held.signal()
            release.wait()
            lock.unlock()
            lock.write()
            held.signal()
            release.wait()
            lock.unlock()
            finished.signal()
        }
        held.wait()
        let first = store.directoryLaunch
        // Skip blocking getters if the first probe already found an exclusive lock.
        let ordinary = first != nil && store.isAdopted && exact((store.current(), store.isHosted), host, hosted: true)
        let second = store.directoryLaunch
        let readerExcludesWriter = !canWrite()
        release.signal()

        held.wait()
        let refused = store.directoryLaunch == nil
        let writerExcludesWriter = !canWrite()
        release.signal()
        finished.wait()

        check("OHR06 a concurrent reader allows an exact directory snapshot", exact(first, host, hosted: true))
        check("OHR07 ordinary reads share the same adopted state", ordinary)
        check("OHR08 a second directory inquiry still sees the exact launch", exact(second, host, hosted: true))
        check("OHR09 the remaining reader excludes a writer", readerExcludesWriter)
        check("OHR10 a held writer refuses directory publication", refused)
        check("OHR11 a held writer excludes another writer", writerExcludesWriter)
        check("OHR12 release restores access without changing the launch",
              canWrite() && exact(store.directoryLaunch, host, hosted: true))

        var inherited = environment
        inherited[HostContext.inheritedKey] = "1"
        let child = HostContext.read(environment: inherited, pid: 41, headless: true)
        store.setForTesting(child)
        check("OHR13 an inherited launch keeps the host variables but is not hosted",
              child.inherited && child.hostValue != nil && !store.isHosted && exact(store.directoryLaunch, child, hosted: false))
        var supervised = environment
        supervised[Supervisor.supervisedKey] = "1"
        let member = HostContext.read(environment: supervised, pid: 41, headless: true)
        store.setForTesting(member)
        check("OHR14 supervision also prevents hosted status",
              member.supervised && !store.isHosted && exact(store.directoryLaunch, member, hosted: false))
        let chat = HostContext.read(environment: environment, pid: 41, headless: false)
        store.setForTesting(chat)
        check("OHR15 a foreground chat with host variables stays unhosted",
              !chat.headless && !store.isHosted && exact(store.directoryLaunch, chat, hosted: false))
        let terminal = HostContext.read(environment: [HostContext.instanceKey: instance, HostContext.imageKey: "41:2"],
                                        pid: 41, headless: true)
        store.setForTesting(terminal)
        check("OHR16 a terminal daemon still publishes an adopted nonhost launch",
              terminal.hostValue == nil && !store.isHosted && exact(store.directoryLaunch, terminal, hosted: false))

        var replacement = host
        replacement.instanceID = String(repeating: "b", count: 32)
        replacement.image = 4
        replacement.parent = HostPeer.Parent(pid: 32, seconds: 456, micros: 8)
        replacement.nonce = nil
        replacement.features = []
        replacement.maximum = 1
        store.setForTesting(replacement)
        check("OHR17 a replacement without nonce or features still publishes its exact hosted state",
              store.isHosted && exact(store.directoryLaunch, replacement, hosted: true))
        replacement.adopted = false
        store.setForTesting(replacement)
        check("OHR18 an unadopted state keeps its existing ID and stays unpublished",
              !store.isHosted && store.directoryLaunch == nil && store.current().instanceID == replacement.instanceID)
        store.setForTesting(host)
        store.setForTesting(nil)
        check("OHR19 reset withdraws the adopted launch", !store.isAdopted && !store.isHosted && store.directoryLaunch == nil)
        let reset = store.current()
        check("OHR20 reset restores a stable bare instance without prior host metadata",
              HostContext.isInstanceID(reset.instanceID) && store.current().instanceID == reset.instanceID &&
                  reset.image == 1 && reset.parent == nil && reset.hostValue == nil && reset.nonce == nil &&
                  reset.features.isEmpty && reset.maximum == 1 && !reset.headless && store.directoryLaunch == nil)
    }
}
