import Foundation
import Security
import FleetBridgeCore
import FleetBridgeMacTransport

public protocol ServiceCredentials:AnyObject {
    func load(account:UUID)throws->String?
    func save(_ token:String,account:UUID)throws
}

public final class KeychainServiceCredentials:ServiceCredentials {
    public init() {}
    private func query(_ account:UUID)->[String:Any] {
        [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"dev.fleetbridge.mobile-publisher",kSecAttrAccount as String:account.uuidString]
    }
    public func load(account:UUID)throws->String? {
        var q=query(account);q[kSecReturnData as String]=true;q[kSecMatchLimit as String]=kSecMatchLimitOne
        var item:CFTypeRef?
        let result=SecItemCopyMatching(q as CFDictionary,&item)
        if result==errSecItemNotFound {return nil}
        guard result==errSecSuccess,let data=item as? Data,let token=String(data:data,encoding:.utf8),Self.valid(token) else {throw FleetBridgeError.unavailable}
        return token
    }
    public func save(_ token:String,account:UUID)throws {
        guard Self.valid(token) else {throw FleetBridgeError.invalid}
        let q=query(account),data=Data(token.utf8)
        let result=SecItemUpdate(q as CFDictionary,[kSecValueData as String:data] as CFDictionary)
        if result==errSecItemNotFound {
            var add=q;add[kSecValueData as String]=data;add[kSecAttrAccessible as String]=kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(add as CFDictionary,nil)==errSecSuccess else {throw FleetBridgeError.unavailable}
        } else if result != errSecSuccess {throw FleetBridgeError.unavailable}
    }
    static func valid(_ token:String)->Bool {token.range(of:"^[A-Za-z0-9_-]{43}$",options:.regularExpression) != nil}
}

/// Explicit fixture/development override keeps process tests out of real Keychain.
public final class FileServiceCredentials:ServiceCredentials {
    private let url:URL
    public init(url:URL) {self.url=url}
    public func load(account:UUID)throws->String? {
        guard let data=try ServicePrivateFiles.read(url,maximumBytes:4096),let text=String(data:data,encoding:.utf8) else {return nil}
        let token=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard KeychainServiceCredentials.valid(token) else {throw FleetBridgeError.invalid};return token
    }
    public func save(_ token:String,account:UUID)throws {
        guard KeychainServiceCredentials.valid(token) else {throw FleetBridgeError.invalid}
        try ServicePrivateFiles.write(Data(token.utf8),to:url,maximumBytes:4096)
    }
}
