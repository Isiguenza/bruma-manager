import Foundation
import SocketIO
import Combine

class SocketService: ObservableObject {
    static let shared = SocketService()
    
    private var manager: SocketManager?
    private var socket: SocketIOClient?
    
    @Published var isConnected = false
    
    // Callbacks for events
    var onConnect: (() -> Void)?
    var onNewOrder: (() -> Void)?
    var onOrderUpdated: ((String) -> Void)?
    /// Orden cerrada fuera del Pase: (orderId, "COBRADA" | "CANCELADA").
    var onOrderClosed: ((String, String) -> Void)?
    var onOrderRush: ((String) -> Void)?
    var onOrderHold: ((String) -> Void)?
    /// Cambiaron los tiempos de alerta del Pase (Ajustes de otro iPad).
    var onPassSettings: (() -> Void)?
    
    private init() {}
    
    func connect(baseURL: String) {
        guard manager == nil, let url = URL(string: baseURL) else { return }
        
        manager = SocketManager(socketURL: url, config: [
            .log(false),
            .compress,
            .reconnects(true),
            .reconnectAttempts(-1),
            .reconnectWait(2),
        ])
        
        socket = manager?.defaultSocket
        
        setupEventHandlers()
        socket?.connect()
    }
    
    func disconnect() {
        socket?.disconnect()
        socket = nil
        manager = nil
    }

    /// El Pase cambió de servidor (público ↔ restaurante): conectar al nuevo.
    func reconnect(baseURL: String) {
        guard manager?.socketURL.absoluteString != baseURL else { return }
        disconnect()
        isConnected = false
        connect(baseURL: baseURL)
    }
    
    private func setupEventHandlers() {
        socket?.on(clientEvent: .connect) { [weak self] data, ack in
            print("🔌 Socket connected (Dispatch)")
            self?.isConnected = true
            self?.joinRooms()
            self?.onConnect?()
        }
        
        socket?.on(clientEvent: .disconnect) { [weak self] data, ack in
            print("🔌 Socket disconnected (Dispatch)")
            self?.isConnected = false
        }
        
        socket?.on(clientEvent: .error) { data, ack in
            print("❌ Socket error: \(data)")
        }
        
        // Business events
        socket?.on("order:new") { [weak self] data, ack in
            print("🆕 New order received")
            self?.onNewOrder?()
        }
        
        socket?.on("order:updated") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any],
                  let orderId = dict["id"] as? String else {
                print("⚠️ order:updated received but no id field found")
                return
            }
            print("📦 Order updated: \(orderId)")
            if dict["status"] as? String == "cancelled" {
                self?.onOrderClosed?(orderId, "CANCELADA")
            }
            self?.onOrderUpdated?(orderId)
        }

        socket?.on("order:paid") { [weak self] data, _ in
            guard let dict = data.first as? [String: Any],
                  let orderId = dict["id"] as? String else { return }
            self?.onOrderClosed?(orderId, "COBRADA")
            self?.onOrderUpdated?(orderId)
        }
        
        socket?.on("order:rush") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any],
                  let orderId = dict["id"] as? String else { return }
            print("🔥 Order rush: \(orderId)")
            self?.onOrderRush?(orderId)
        }
        
        socket?.on("pass:settings") { [weak self] _, _ in
            self?.onPassSettings?()
        }

        socket?.on("order:hold") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any],
                  let orderId = dict["id"] as? String else { return }
            print("⏸️ Order hold: \(orderId)")
            self?.onOrderHold?(orderId)
        }
    }
    
    private func joinRooms() {
        // Join dispatch room to receive new orders
        socket?.emit("join", "room:dispatch")
        print("🏠 Joined room: dispatch")
    }
}
