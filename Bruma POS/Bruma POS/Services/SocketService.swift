import Foundation
import SocketIO
import Combine

class SocketService: ObservableObject {
    static let shared = SocketService()
    
    private var manager: SocketManager?
    private var socket: SocketIOClient?
    
    @Published var isConnected = false
    
    // Callbacks for events
    var onOrderUpdated: (([String: Any]) -> Void)?
    /// (orderId, tableId)
    var onOrderPaid: ((String, String?) -> Void)?
    var onOnlineOrder: (([String: Any]) -> Void)?
    /// El payload completo: con `enriched == true` ya trae `activeOrder` y unión.
    var onTableUpdated: (([String: Any]) -> Void)?
    /// Lista de quién está en qué mesa y quién cobra qué cuenta (todos los iPads).
    var onPresenceSync: (([[String: Any]]) -> Void)?
    /// Lo que otro iPad captura (sin mandar) en la mesa que este tiene abierta.
    var onCartDraft: (([String: Any]) -> Void)?
    /// Otro iPad liberó una mesa: (tableId, quién).
    var onTableReleased: ((String, String?) -> Void)?
    var onTableLayoutUpdated: (([[String: Any]]) -> Void)?
    var onTableMerged: (([String: Any]) -> Void)?
    var onTableUnmerged: (([String: Any]) -> Void)?
    var onOrderRush: (([String: Any]) -> Void)?
    var onOrderHold: (([String: Any]) -> Void)?
    var onCashRegisterOpened: (() -> Void)?
    var onCashRegisterClosed: (() -> Void)?
    var onCustomerDisplayUpdate: (([String: Any]) -> Void)?
    var onReservationNew: (() -> Void)?
    var onPromotionsUpdated: (() -> Void)?
    var onFlowsUpdated: (() -> Void)?
    /// Otro dispositivo entró a revisar el pedido (id, quién). Nunca se dispara por uno mismo.
    var onOnlineOrderClaimedElsewhere: ((String, String?) -> Void)?
    /// El pedido quedó libre otra vez: quien lo tenía lo soltó, se cayó o se tardó.
    var onOnlineOrderReleased: ((String) -> Void)?
    /// El pedido ya se aceptó o rechazó en algún dispositivo.
    var onOnlineOrderResolved: ((String) -> Void)?
    /// Identidad de ESTA instalación en ejecución, para distinguir "lo aparté yo"
    /// de "lo apartó otro" (el id del socket cambia en cada reconexión).
    static let deviceId = UUID().uuidString
    /// Se dispara en cada RE-conexión (no en la primera) — momento ideal para
    /// re-sincronizar lo que se haya podido perder mientras el socket estuvo caído.
    var onReconnect: (() -> Void)?
    private var hasConnectedOnce = false

    private init() {}
    
    func connect() {
        let url = URL(string: AppEnvironment.current.baseURL)!
        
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
    
    private func setupEventHandlers() {
        socket?.on(clientEvent: .connect) { [weak self] data, ack in
            print("🔌 Socket connected")
            guard let self else { return }
            self.isConnected = true
            self.joinRooms()
            // El servidor borra nuestra presencia al desconectarnos: se reenvía.
            if let last = self.lastPresence {
                self.socket?.emit("presence:set", last)
            }
            // El servidor también tiró nuestro borrador compartido: se reenvía.
            if let draft = self.lastDraft,
               let json = try? JSONSerialization.jsonObject(with: draft.data) {
                self.socket?.emit("cart:draft", ["deviceId": Self.deviceId, "tableId": draft.tableId,
                                                 "by": self.lastPresence?["by"] ?? "", "items": json])
            }
            if self.hasConnectedOnce {
                self.onReconnect?()
            }
            self.hasConnectedOnce = true
        }
        
        socket?.on(clientEvent: .disconnect) { [weak self] data, ack in
            print("🔌 Socket disconnected")
            self?.isConnected = false
        }
        
        socket?.on(clientEvent: .error) { data, ack in
            print("❌ Socket error: \(data)")
        }
        
        // Business events
        socket?.on("order:updated") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any],
                  let orderId = dict["id"] as? String else {
                print("⚠️ order:updated received but no id field found")
                return
            }
            print("📦 Order updated: \(orderId)")
            self?.onOrderUpdated?(dict)
        }
        
        socket?.on("order:paid") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any],
                  let orderId = dict["id"] as? String else {
                print("⚠️ order:paid received but no id field found")
                return
            }
            print("💰 Order paid: \(orderId)")
            self?.onOrderPaid?(orderId, dict["tableId"] as? String)
        }

        socket?.on("order:online") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any] else {
                print("⚠️ order:online received but no payload")
                return
            }
            print("🟢 Online order received: \(dict["id"] as? String ?? "?")")
            self?.onOnlineOrder?(dict)
        }
        
        socket?.on("online_order:claimed") { [weak self] data, _ in
            guard let dict = data.first as? [String: Any], let orderId = dict["orderId"] as? String,
                  dict["deviceId"] as? String != Self.deviceId else { return }
            self?.onOnlineOrderClaimedElsewhere?(orderId, dict["by"] as? String)
        }

        socket?.on("online_order:released") { [weak self] data, _ in
            guard let orderId = (data.first as? [String: Any])?["orderId"] as? String else { return }
            self?.onOnlineOrderReleased?(orderId)
        }

        socket?.on("online_order:resolved") { [weak self] data, _ in
            guard let orderId = (data.first as? [String: Any])?["orderId"] as? String else { return }
            self?.onOnlineOrderResolved?(orderId)
        }

        socket?.on("order:rush") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any],
                  let orderId = dict["id"] as? String else {
                print("⚠️ order:rush received but no id field found")
                return
            }
            print("🔥 Order rush: \(orderId)")
            self?.onOrderRush?(dict)
        }
        
        socket?.on("order:hold") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any],
                  let orderId = dict["id"] as? String else {
                print("⚠️ order:hold received but no id field found")
                return
            }
            print("⏸️ Order hold: \(orderId)")
            self?.onOrderHold?(dict)
        }
        
        socket?.on("table:updated") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any],
                  let tableId = dict["id"] as? String else {
                print("⚠️ table:updated received but no id field found")
                return
            }
            print("🪑 Table updated: \(tableId)")
            self?.onTableUpdated?(dict)
        }

        socket?.on("table:released") { [weak self] data, _ in
            guard let dict = data.first as? [String: Any],
                  let tableId = dict["tableId"] as? String,
                  dict["deviceId"] as? String != Self.deviceId else { return }
            let by = (dict["by"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            self?.onTableReleased?(tableId, by)
        }

        socket?.on("cart:draft") { [weak self] data, _ in
            if let dict = data.first as? [String: Any] { self?.onCartDraft?(dict) }
        }

        socket?.on("presence:sync") { [weak self] data, _ in
            let dict = data.first as? [String: Any]
            self?.onPresenceSync?(dict?["devices"] as? [[String: Any]] ?? [])
        }

        socket?.on("table:layout:updated") { [weak self] data, ack in
            guard let arr = data.first as? [[String: Any]] else {
                print("⚠️ table:layout:updated received but no array found")
                return
            }
            print("🗺️ Table layout updated: \(arr.count) tables")
            self?.onTableLayoutUpdated?(arr)
        }

        socket?.on("table:merged") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any] else {
                print("⚠️ table:merged received but no data found")
                return
            }
            print("🔗 Tables merged: \(dict["id"] ?? "?")")
            self?.onTableMerged?(dict)
        }

        socket?.on("table:unmerged") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any] else {
                print("⚠️ table:unmerged received but no data found")
                return
            }
            print("🔓 Tables unmerged: \(dict["id"] ?? "?")")
            self?.onTableUnmerged?(dict)
        }

        socket?.on("cash_register:opened") { [weak self] data, ack in
            print("💵 Cash register opened")
            self?.onCashRegisterOpened?()
        }
        
        socket?.on("cash_register:closed") { [weak self] data, ack in
            print("💵 Cash register closed")
            self?.onCashRegisterClosed?()
        }
        
        socket?.on("customer_display:update") { [weak self] data, ack in
            guard let dict = data.first as? [String: Any] else { return }
            print("📺 customer_display:update received")
            self?.onCustomerDisplayUpdate?(dict)
        }

        socket?.on("reservation:new") { [weak self] _, _ in
            print("📅 reservation:new received")
            self?.onReservationNew?()
        }

        socket?.on("promotions:updated") { [weak self] _, _ in
            print("🏷️ promotions:updated received")
            self?.onPromotionsUpdated?()
        }

        socket?.on("flows:updated") { [weak self] _, _ in
            print("🧭 flows:updated received")
            self?.onFlowsUpdated?()
        }

        // Lista de espera (tab del iPad). Por NotificationCenter y no un
        // callback: el VM vive en la vista, no en POSViewModel.
        socket?.on("waitlist:updated") { _, _ in
            NotificationCenter.default.post(name: Notification.Name("waitlistUpdated"), object: nil)
        }
    }
    
    private func joinRooms() {
        // Join POS room to receive updates
        socket?.emit("join", "room:pos")
        socket?.emit("join", "room:tables")
        socket?.emit("join", "room:customer_display")
        print("🏠 Joined rooms: pos, tables, customer_display")
    }
    
    func joinCustomerDisplayRoom() {
        socket?.emit("join", "room:customer_display")
        print("📺 Joined room: customer_display")
    }
    
    func emitOnlineOrderClaim(orderId: String, by: String?) {
        socket?.emit("online_order:claim", ["orderId": orderId, "deviceId": Self.deviceId, "by": by ?? ""])
    }

    /// Mesa abierta y cuenta en cobro de ESTE iPad (nil = ninguna). Se manda solo
    /// cuando cambia; el servidor reparte la lista a todos.
    private var lastPresence: [String: String]?
    func emitPresence(by: String?, tableId: String?, payingOrderId: String?, force: Bool = false) {
        let payload: [String: String] = [
            "deviceId": Self.deviceId,
            "by": by ?? "",
            "tableId": tableId ?? "",
            "payingOrderId": payingOrderId ?? "",
        ]
        guard force || payload != lastPresence else { return }
        lastPresence = payload
        if isConnected { socket?.emit("presence:set", payload) }
    }

    /// Renglones sin mandar de la mesa abierta (vacío = ya no hay). Se manda solo
    /// si cambió; el servidor lo reenvía solo a quien tenga esa mesa abierta.
    private var lastDraft: (tableId: String, data: Data)?
    func emitCartDraft(tableId: String, by: String?, items: [CartItem]) {
        // Nada que compartir y nada compartido antes en esta mesa: no hay aviso.
        if items.isEmpty, lastDraft?.tableId != tableId { return }
        guard let data = try? JSONEncoder().encode(items) else { return }
        if let last = lastDraft, last.tableId == tableId, last.data == data { return }
        guard isConnected,
              let json = try? JSONSerialization.jsonObject(with: data) else { return }
        lastDraft = (tableId, data)
        socket?.emit("cart:draft", ["deviceId": Self.deviceId, "tableId": tableId, "by": by ?? "", "items": json])
    }

    func emitTableRelease(tableId: String, by: String?) {
        socket?.emit("table:release", ["tableId": tableId, "deviceId": Self.deviceId, "by": by ?? ""])
    }

    func emitOnlineOrderRelease(orderId: String) {
        socket?.emit("online_order:release", ["orderId": orderId, "deviceId": Self.deviceId])
    }

    func emitCustomerDisplayUpdate(_ payload: [String: Any]) {
        socket?.emit("customer_display:update", payload)
    }
}
