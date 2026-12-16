import Foundation
@preconcurrency import Dispatch
@preconcurrency import Network
import FleetBridgeCore

/// Both interfaces bind IPv4 loopback only. Each listener owns its routing role.
public final class ServiceHTTPServer:@unchecked Sendable {
    private let listener:NWListener
    private let queue=DispatchQueue(label:"dev.fleetbridge.http")
    private let maximumBodyBytes:Int
    private let handler:@Sendable(ServiceHTTPRequest)async->ServiceHTTPResult
    private var connections:[ObjectIdentifier:NWConnection]=[:]
    private var ready:CheckedContinuation<UInt16,Error>?
    private var started=false
    private var stopped=false
    private var stopWaiters:[CheckedContinuation<Void,Never>]=[]
    public init(port:UInt16=0,maximumBodyBytes:Int,handler:@escaping @Sendable(ServiceHTTPRequest)async->ServiceHTTPResult)throws {
        self.maximumBodyBytes=maximumBodyBytes;self.handler=handler
        let parameters=NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:NWEndpoint.Port(rawValue:port)!)
        parameters.allowLocalEndpointReuse=false
        listener=try NWListener(using:parameters)
    }
    public func start()async throws->UInt16 {
        try await withCheckedThrowingContinuation {continuation in
            queue.async { [self] in
                guard !self.started else {continuation.resume(throwing:FleetBridgeError.conflict);return}
                self.started=true;self.ready=continuation
                self.listener.stateUpdateHandler={ [weak self] state in
                    guard let self else {return}
                    switch state {
                    case .ready:
                        if let continuation=self.ready {self.ready=nil;continuation.resume(returning:self.listener.port?.rawValue ?? 0)}
                    case .failed:
                        if let continuation=self.ready {self.ready=nil;continuation.resume(throwing:FleetBridgeError.unavailable)}
                        self.cancelConnections()
                    case .cancelled:
                        self.finishStop()
                        if let continuation=self.ready {self.ready=nil;continuation.resume(throwing:FleetBridgeError.unavailable)}
                    default:break
                    }
                }
                self.listener.newConnectionHandler={ [weak self] connection in self?.accept(connection)}
                self.listener.start(queue:self.queue)
                self.queue.asyncAfter(deadline:.now()+5) {
                    if let continuation=self.ready {self.ready=nil;self.listener.cancel();continuation.resume(throwing:FleetBridgeError.unavailable)}
                }
            }
        }
    }
    public func stop()async {
        await withCheckedContinuation {continuation in
            queue.async {
                if self.stopped {continuation.resume();return}
                self.stopWaiters.append(continuation);self.listener.cancel();self.cancelConnections()
                self.queue.asyncAfter(deadline:.now()+2) {self.finishStop()}
            }
        }
    }
    private func finishStop() {stopped=true;let waiters=stopWaiters;stopWaiters.removeAll();for waiter in waiters {waiter.resume()}}
    private func cancelConnections() {for connection in connections.values {connection.cancel()};connections.removeAll()}
    private func accept(_ connection:NWConnection) {
        guard connections.count<16 else {connection.cancel();return}
        connections[ObjectIdentifier(connection)]=connection;connection.start(queue:queue)
        let timeout = startTimeout(for: connection, after: 5)
        receive(connection,buffer:Data(),timeout:timeout)
    }
    private func startTimeout(for connection: NWConnection, after seconds: TimeInterval) -> DispatchWorkItem {
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let connection else { return }
            connection.cancel()
            self?.connections.removeValue(forKey: ObjectIdentifier(connection))
        }
        queue.asyncAfter(deadline: .now() + seconds, execute: timeout)
        return timeout
    }
    private func send(_ result: ServiceHTTPResult, head: Bool = false, keepAlive: Bool = false,
                      requestsLeft: Int = 0, to connection: NWConnection, timeout: DispatchWorkItem) {
        let isOpen = keepAlive && requestsLeft > 0 && result.status == 200
        connection.send(content: result.encoded(head: head, keepAlive: isOpen), completion: .contentProcessed { [weak self] error in
            timeout.cancel()
            guard let self, error == nil, isOpen, self.connections[ObjectIdentifier(connection)] != nil else {
                connection.cancel()
                self?.connections.removeValue(forKey: ObjectIdentifier(connection))
                return
            }
            // An idle client cannot keep a loopback slot open indefinitely.
            let idle = self.startTimeout(for: connection, after: 2)
            self.receive(connection, buffer: Data(), timeout: idle, requestsLeft: requestsLeft, idle: true)
        })
    }

    private func receive(_ connection: NWConnection, buffer: Data, timeout idleOrRequest: DispatchWorkItem, requestsLeft: Int = 16, idle: Bool = false) {
        let limit=16384+maximumBodyBytes
        connection.receive(minimumIncompleteLength:1,maximumLength:max(1,min(65536,limit+1-buffer.count))) { [weak self] data,_,finished,error in
            guard let self else {connection.cancel();return}
            let buffer=buffer+(data ?? Data())
            if idle, buffer.isEmpty, finished || error != nil {
                idleOrRequest.cancel()
                connection.cancel()
                self.connections.removeValue(forKey: ObjectIdentifier(connection))
                return
            }
            let timeout: DispatchWorkItem
            if idle, !buffer.isEmpty {
                idleOrRequest.cancel()
                timeout = self.startTimeout(for: connection, after: 5)
            } else {
                timeout = idleOrRequest
            }
            do {
                guard buffer.count<=limit else {throw ServiceHTTPError(status:413,message:"Request Too Large")}
                if let request=try ServiceHTTPRequest.parse(buffer,maximumBodyBytes:self.maximumBodyBytes) {
                    let handler=self.handler
                    let deadline: DispatchWorkItem
                    if request.isMobileMusicAction {
                        // SSH and the source helper may need longer than the request read deadline.
                        timeout.cancel()
                        deadline = self.startTimeout(for: connection, after: 14)
                    } else {
                        deadline = timeout
                    }
                    Task {
                        let result=await handler(request)
                        self.queue.async {
                            self.send(result, head: request.method == "HEAD", keepAlive: request.supportsKeepAlive && !finished,
                                      requestsLeft: requestsLeft - 1, to: connection, timeout: deadline)
                        }
                    }
                } else if finished || error != nil {self.send(ServiceHTTPResult(status:400,message:"Bad Request"),to:connection,timeout:timeout)}
                else {self.receive(connection,buffer:buffer,timeout:timeout,requestsLeft:requestsLeft,idle:idle && buffer.isEmpty)}
            } catch let error as ServiceHTTPError {self.send(ServiceHTTPResult(status:error.status,message:error.message),to:connection,timeout:timeout)}
            catch {self.send(ServiceHTTPResult(status:400,message:"Bad Request"),to:connection,timeout:timeout)}
        }
    }
}
