# Bruma Manager

Monorepo para el sistema de restaurante de Cocina Bruma: backend, panel admin web,
apps de iOS (POS de iPad, comandas de iPhone, dispatch de delivery) y servidor de
impresión.

## Mantener este archivo actualizado

Al terminar una tarea no trivial (feature nueva, bug fix con causa no obvia,
cambio de arquitectura), agregar una nota breve aquí si el hallazgo es
durable y no es obvio con solo leer el código — mismo criterio que el resto
del archivo: gotchas, convenciones, decisiones de arquitectura. No convertir
esto en un changelog cronológico de tareas (para eso está `git log`); si algo
deja de aplicar, corregirlo o borrarlo en vez de apilar notas viejas.

## Mapa del repo

- **`app/`, `components/`, `lib/`** — panel admin/dashboard Next.js (App Router),
  Drizzle ORM + Neon Postgres (`drizzle/`, `drizzle.config.ts`). `package.json`
  name: `pos-espantapajaros`.
- **`api-server/`** — backend Express (REST + Socket.IO) que consumen TODOS los
  clientes (POS, Mobile, Dispatch, panel web). Producción:
  `https://api.cocinabruma.com.mx`. Rutas en `api-server/src/routes/*.ts`,
  eventos de socket en `api-server/src/sockets/events.ts`.
- **`Bruma POS/`** — proyecto Xcode (`Bruma POS.xcodeproj`) con DOS targets que
  comparten código real (ver sección de abajo):
  - `Bruma POS/Bruma POS/` — target "Bruma POS", iPad, POS completo (pagos,
    caja registradora, mapa de mesas, split de cuenta).
  - `Bruma POS/Bruma POS Mobile/` — target "Bruma POS Mobile", iPhone,
    solo-comandar (sin pagos/caja) para meseros.
- **`Bruma_waitress/`** — app de mesero VIEJA e independiente (su propio
  Models/Services/ViewModels, sin compartir código con POS). Se está
  retirando a favor de "Bruma POS Mobile" una vez validada en TestFlight —
  no seguir arreglando bugs ahí, el destino es Bruma POS Mobile.
- **`BRUMA_Dispatch/`** — proyecto Xcode. Nació como KDS de cocina; hoy cocina
  usa comanda impresa, así que se repurposó como **"Pase"** (expeditor): un
  iPad fijo en la ventana donde alguien marca cada platillo conforme sale.
  Tap por platillo → `POST /api/order-items/batch-ready` (`deliveredToTable`);
  tap de nuevo → `batch-unready`. **Unidad del board = la RONDA (batch), no la
  orden**: `convertOrdersToBatches` parte cada orden por gaps de 30s entre
  `createdAt` de los items, así que dos rondas de la misma mesa son dos
  tarjetas independientes. Una tarjeta se va del board cuando SUS platillos
  están entregados, sin esperar a las otras rondas de esa mesa. La detección de
  completadas y las "fotos" (`snapshots`) son a nivel batch; todo eso vive en
  `OrdersViewModel.rebuild()`, que NO toca red: se llama tras cada fetch y tras
  cada toque (por eso el check responde al instante). El backend pasa la orden a
  `ready` solo cuando TODOS sus items están entregados. Franja inferior de
  "recién entregadas" con Deshacer (60s) — revierte solo lo que entregó el
  último toque; estado optimista en `deliveredOverride`.
  **UI = riel horizontal oscuro** (`ContentView.PassRail` + `TicketCardView`),
  la ronda más antigua a la izquierda. Las vistas reciben structs ya resueltos
  (`PassTicket`/`PassSection`/`PassItem`, Equatable) y NUNCA observan el
  ViewModel; los cronómetros son `TimelineView` locales, no un `@Published`
  que redibuje el board cada segundo.
  **Gotchas del Pase:** (1) `GET /api/orders` no ordena los items y Postgres
  los regresa en otro orden cada vez que se actualiza una fila (p.ej. al
  marcarla entregada) — `makeBatches` ordena por `(createdAt, id)`; sin eso los
  platillos brincan de lugar y el id de la ronda (`<orderId>_<primer raíz>`)
  cambia. (2) El sonido depende de **items nunca vistos** (`seenItemIds`), no
  de ids de ronda ni del evento `order:new` (que el backend también emite al
  dividir cuentas): antes volvía a sonar al marcar/deshacer. (3) Bebidas van
  hasta arriba en su propia sección, incluidas las que son hijo de un paquete
  (se sacan de debajo del padre y llevan la etiqueta "PAQUETE · <padre>"). (4)
  Con filtro alimentos/bebidas, completar, "Entregar todo" y Deshacer solo
  cuentan lo que esa estación ve. (5) Para probar sin tocar producción: lanzar
  en Debug con el argumento `-passDemo` (`DemoBackend.swift`) — un toque en el
  simulador contra el API real marca el platillo entregado en el restaurante.
  Cada tarjeta tiene botón "Reimprimir" → `POST /api/orders/:id/reprint-comanda`
  con `itemIds` de esa ronda (el endpoint acepta `itemIds` opcional: con él
  reimprime solo esos items, sin él toda la orden). La reimpresión manda
  `isReprint: true` y el print-server pone "REIMPRESION" en grande arriba de cada
  ticket de estación, para que cocina no la prepare dos veces (cambio solo de
  servidor: el Pase no se toca).
  El nombre de carpeta/target sigue siendo `BRUMA_Dispatch` (solo cambió el
  título en la UI).
  **Tabs Comandas · Cocina** (`PassRootView` en `BRUMA_DispatchApp.swift`, `.tabItem`
  porque la app soporta iOS 17). La TabView de iPad le mete a cada tab el alto de la
  barra flotante; `.underFloatingTabBar()` sube el encabezado al renglón de la barra
  (el encabezado deja libre el centro). Tab Cocina = `KitchenView` (métricas del
  servidor). Tarjeta: mesero (`GET /orders` agrega `waiterName`, consulta aparte para
  no arrastrar `pinHash`), "N PERS"; reimprimir pide confirmación en el pie (5 s).
  **Tiempos de alerta** por estación (alimentos / bebidas) viven en el servidor
  (`GET/PUT /api/pass/settings`, `restaurant_settings.pass_alert_thresholds` jsonb,
  SQL crudo con defaults si falta la columna; socket `pass:settings`) y van en cada
  `PassTicket.alert`; también son el corte de "a tiempo" de las métricas.
  **Sin conexión:** `APIService` prueba el dominio público y, si no hay RED (no un
  error del servidor), el del restaurante `http://192.168.0.152:4000` (puerto
  publicado en el `docker-compose.override.yml`; `BRUMA-Dispatch-Info.plist` permite
  http local). Sin ninguno: el tablero se queda (último fetch cacheado en disco) y
  las marcas van a una cola en `UserDefaults` que se manda en orden al volver
  (relojito amarillo en la palomita). Ojo: sin internet el server del restaurante
  tampoco alcanza Neon; el respaldo sirve de verdad hasta la fase 2 de
  `docs/OFFLINE_PLAN.md`.
- **`print-server/`** — servidor Node para impresión de comandas/tickets
  (Docker + túnel ngrok).
- **Servidor de producción** (`ssh bruma`): Docker Compose con
  `bruma-manager-{api-server,nextjs,print-server}-1`. **Gotcha:** el DNS de
  los contenedores reenvía a Tailscale MagicDNS (`100.100.100.100`) porque así
  estaba el host al crearlos. Si Tailscale se desloguea (key vencida), los
  contenedores no resuelven nada y TODA query a Neon falla con
  `NeonDbError: Error connecting to database: AbortError` — parece caída de
  Neon pero no lo es. Revisar `tailscale status` primero; re-loguear lo
  arregla sin reiniciar (o `docker restart` para que tomen el DNS actual).
  Lo mismo pasa **después de reiniciar el servidor**: los contenedores
  arrancan antes que Tailscale, se quedan sin DNS (`EAI_AGAIN`, `fetch
  failed` contra Neon, la API da 500) aunque `tailscale status` ya se vea
  bien. Arreglo: `docker restart bruma-manager-{api-server,nextjs,print-server}-1`.
- Varios `.md` en la raíz (`WALLET_SETUP.md`, `WHATSAPP_BUSINESS_SETUP.md`,
  `RESERVATIONS_SETUP.md`, `FLUJOS_PERSONALIZADOS.md`, etc.) son notas de
  features específicas, mayormente históricas — no son la fuente de verdad
  del estado actual del código.
- **Web pública de pedidos en línea** (menú/checkout para clientes) vive en
  un repo aparte, fuera de este monorepo:
  `/Users/inakisiguenza/Desktop/Dev/BRUMA Web/bruma-nextjs`. Es un sitio
  Next.js estático (sin servidor Next.js corriendo) que consume el mismo
  `api-server`. Sus secrets `NEXT_PUBLIC_*` (p.ej. la publishable key de
  Stripe) se configuran en Vercel y se inyectan en build time — cambiarlos
  requiere un redeploy, no basta con guardarlos.

## Bruma POS Mobile: arquitectura de target compartido

"Bruma POS Mobile" NO es una copia de POS — comparte los archivos reales vía
membresía de target múltiple de Xcode (`PBXFileSystemSynchronizedRootGroup`,
formato de proyecto Xcode 16+). Esto es intencional: elimina la clase de bug
que tenía Waitress (dos copias de código que divergen).

**Compartido con "Bruma POS" (mismo archivo físico, doble Target Membership,
NUNCA se modifica para agregar comportamiento específico de Mobile):**
`ViewModels/POSViewModel.swift`, `Models/`, `Services/`, `Styles/`,
`Config/Environment.swift`.

**Regla dura:** si `POSViewModel.swift` (u otro archivo compartido) referencia
un tipo que vive en un archivo exclusivo de POS (p.ej. algo en `Views/` de
iPad), NO se comparte ese archivo completo con Mobile. Se duplica SOLO la
definición mínima del tipo/constante en
`Bruma POS/Bruma POS Mobile/POSViewModelTypeShims.swift` (vive dentro de la
carpeta ya sincronizada del target Mobile, sin pasos manuales de Xcode). Como
es un target/módulo distinto al de POS, no hay conflicto de nombres con la
definición real de POS. Ejemplos ya duplicados ahí: `MapGridMetrics`,
`PromotionGroup`, `CartRenderElement`, `POSConstants`.

**Gotcha del `.pbxproj` — `membershipExceptions` es opt-in, no opt-out:** la
lista en `PBXFileSystemSynchronizedBuildFileExceptionSet` ("Exceptions for
'Bruma POS' folder in 'Bruma POS Mobile' target") es la ÚNICA fuente de qué
archivos de la carpeta compartida (`Models/`, `Services/`, `Styles/`, etc.)
también compilan en Mobile — un archivo nuevo en esas carpetas NO se comparte
solo, hay que agregarlo a mano a `membershipExceptions`. Ya pasó: se agregó
`Services/LocalNotifications.swift` (feature de notificaciones locales de
pedidos en línea) y `POSViewModel.swift` (compartido) lo referencia, pero
nadie lo sumó a la lista → Mobile dejó de compilar (`cannot find
'LocalNotificationManager' in scope`) sin que nadie tocara código de Mobile.
Si Mobile no compila después de agregar algo a `Services/`/`Models/`/`Styles/`
en el target POS, este archivo es sospechoso #1 antes de buscar el bug en
otro lado.

**Gate de admin en Mobile:** `POSViewModel.employeeRole == "admin"` (mismo
patrón que `canEditLayout` en POS) gatea el botón "Imprimir Cuenta" del
carrito (`ComandasCartView.footer`) y el tab "Empleados" completo
(`ComandasRootView.tabsContainer`, con un `onChange(of: vm.employeeRole)` que
regresa a la tab de Mesas si el rol deja de ser admin en la misma sesión de
la app — incluye el caso del auto-relock, si otro empleado sin admin
desbloquea la sesión). "Lealtad" es visible para cualquier rol. El tab de
Empleados de Mobile (`ComandasEmployeesView.swift`, propio
de Mobile, no reusa `EmployeeSelectionView` de iPad) es una lista simple en
vez del grid de iPad, con historial de órdenes por empleado vía
`APIService.fetchEmployeeOrders(userId:)` en una hoja aparte — ese endpoint
filtra `source=employee` (consumos internos), no todas las órdenes de mesa
que el empleado atendió como mesero.

**Gotcha de `Styles/FlatStyles.swift` (compartido):** `FlatCard`,
`FlatCardTinted`, `FlatPill`, `FlatSection` son `ViewModifier` structs, NO
tienen convenience `View extension` (`.flatCard(...)` no existe). Se usan
como `.modifier(FlatCard(cornerRadius: 12))`, igual que ya hace POS en
`PaymentView.swift`/`CartView.swift`/`SplitBillViews.swift`.

**Archivos propios de Mobile** viven en `Bruma POS/Bruma POS Mobile/` y su
`Views/` — nunca tocar los archivos del target "Bruma POS" para hacerle
cambios a Mobile.

**Variantes de precio = un paso de flujo, no una hoja:** elegir variante se
pinta INLINE en el mismo contenedor donde corren los nodos de flujo v2
(`ProductGridView.variantScreen` en iPad, `MobileVariantNode` en
`ComandasOrderTakingView` en iPhone), reusando `FlowOptionCard`/
`MobileFlowOption` — esas tarjetas reciben la etiqueta de precio ya
formateada (`priceLabel`), porque un flujo muestra el delta (`+$20`) y una
variante el precio absoluto. `showVariantDialog` + `selectedProductForVariant`
siguen siendo el estado (sin cambios en el VM compartido); lo que cambió es
quién lo dibuja. Las hojas inferiores (`ProductAddDialog` /
`ComandasProductAddDialog`) quedaron SOLO para notas — si vuelves a meter
variantes ahí, se rompe la continuidad con el flujo que arranca justo después
de elegir variante.

**Flujos v2 — variantes de hijos de categoría:** `flow_node_options.allow_variant_choice`
también aplica a `source='category'`, pero por compatibilidad solo cambia la
expansión cuando está prendido: apagado sigue dando una opción por variante;
prendido da una tarjeta por producto y el composer inserta el nodo sintético de
variante. `variant_price_deltas` es JSON nullable; para una opción de producto
usa `{ "Mineral": 5 }`, y para una categoría el editor guarda
`{ "<productId>::Mineral": 5 }` (el resolver acepta también la clave corta),
de modo que Limonada/Naranjada pueden llevar +$5 sin cobrar cada bebida Mineral.
**Etiquetas del nodo de variante vs. nombre del hijo — no los unifiques:** las
opciones del nodo sintético "Variante" se etiquetan con el nombre de la VARIANTE
("Natural", "Mineral"); el producto ya va en el `subtitle` del nodo. El nombre
del item hijo NO se deriva de esa etiqueta: `buildItems` (TS y Swift) refina el
nombre que el hijo YA tiene, puesto por la opción anfitriona
(`withVariantName(children[i].productName, variante)`), con la misma regla de
no duplicar la variante. Ya se rompió una vez al revés: con `label` = nombre del
producto las dos tarjetas decían "Limonada" y "Limonada"; si lo "arreglas"
cambiando solo la etiqueta, el hijo pasa a llamarse "Mineral". Los vectores
`engine-vectors.json` fijan las dos mitades a la vez.

`drizzle/manual_flow_branches.sql` ya está aplicada en Neon. La migración
`drizzle/manual_flow_node_option_variant_price_deltas.sql` queda
sin aplicar: se ejecuta el SQL manualmente en Neon; **nunca** `npm run db:migrate`.

**Gotcha de flujos personalizados por categoría:** en
`POSViewModel.buildFlowCartItem`, los pasos de flujo tipo `frosting`/`topping`
solo deben llenar `frostingId`/`dryToppingId` (columnas con FK a las tablas
`frostings`/`dry_toppings`) cuando la selección es una fila real de esas
tablas. Si el paso trae opciones propias del flujo personalizado
(`ModifierOption`, tabla `modifier_options`), su `id` NO existe en
`frostings`/`dry_toppings` — debe guardarse en `customModifiers` (JSON), igual
que ya hacía el caso `extra`. Guardar ese id en `frostingId`/`dryToppingId`
revienta el insert de `order_items` por violación de FK al mandar el pedido.

**Flujos por nivel — precedencia:** `modifier_steps` guarda pasos de flujo
para categoría O subcategoría (`category_id` y `subcategory_id`, ambos
nullable, exactamente uno seteado). La resolución del flujo efectivo de un
producto vive en `api-server/src/routes/flows.ts` (`GET /api/products/:id/flow`,
lo único que consume el POS) y su espejo en `app/api/products/[id]/flow`:
producto (`product_flows`) > subcategoría > categoría > default. Cada nivel
solo aplica si tiene pasos; si no, cae al siguiente. Los editores viven en
`/inventory/categories/[id]/flow` y `/inventory/subcategories/[id]/flow`, ambos
usan `<FlowEditor>` con `allowedStepTypes` limitado a los 4 tipos normalizados.
`GET /api/categories` marca `hasCustomFlow` tanto en la categoría como en cada
subcategoría.

**Comanda = IMAGEN (Montserrat), con respaldo a texto.** `print-server/comandaImage.js`
dibuja cada ticket de estación con sharp/Pango y lo manda como raster (GS v 0 en franjas
de 128 renglones). Qué se imprime lo arma `buildComandaModel` en `server.js` con las
MISMAS reglas que `buildComandaTicket` (el de texto): si cambias una regla, cambia las
dos. Si el dibujo falla, ESA estación sale en texto; `COMANDA_TEXT_MODE=1` fuerza
texto. La fuente está en `print-server/fonts/` (OFL) y se carga con `FONTCONFIG_FILE`
(Alpine no trae fuentes). **En macOS el sharp precompilado usa CoreText e ignora esa
fuente**: probar en Docker (`POST /print-comanda/preview` → PNG;
`POST /print-comanda/test` → muestra en la impresora de TICKETS, no en cocina). El
dibujo recorta cada texto a la tinta: por eso cantidad y nombre van en renglones
armados a mano con un "puntal" blanco (`renderLine`) — si no, un acento desalinea.
**Envío de comandas = `streamToPrinter`:** contesta al api-server al conectar (espera
máx. 8 s y luego REINTENTA → comanda doble) y nunca corta a media transmisión (antes
había un `destroy` fijo a 5 s; una mesa grande son ~250 KB y ~7 s). La reimpresión
(`isReprint`) pone franja negra "REIMPRESIÓN" en cada estación.

**Comanda de cocina — nombre del item:** `api-server/src/lib/kitchenPrint.ts`
(`printKitchenComanda`, la ruta canónica de impresión) arma el nombre así:
`comandaItemName` invierte "Producto - Variante" → "Variante - Producto" (en
cocina se lee primero el tamaño), y si el producto tiene subcategoría se le
antepone: `"Frío - Capuccino"` (o `"Frío - Grande - Capuccino"` con variante).
El ticket de cuenta/pre-cuenta NO invierte ni prefija.
**Un ticket por estación:** `kitchenPrint.ts` manda `station` por item
(`stationFor`: categoría "Café" → `cafe`, "Postres" → `postres` — por NOMBRE de
categoría; Café también es `is_beverage`, por eso va antes — `isBeverage` →
`bebidas`, resto → `alimentos`) y `/print-comanda` (`splitComandaByStation`)
imprime un ticket con corte por estación en ese orden, en un solo envío a la
impresora. Un incluido de paquete de barra (bebida/café/postre) sale en el
ticket de SU estación con "(Paquete: <padre>)"; un incluido de comida (la
entrada) sale debajo de su padre. Sin `station` (clientes que imprimen directo) cae a
`isBeverage`. Si solo hay comida, el título sigue siendo "COMANDA". Pie de la
comanda = fecha + hora de CDMX ("14/12/2026 · 12:35 a.m.").
**El POS (iPad/Mobile) NO imprime comandas: solo el api-server.** Bruma POS
mandaba además su propia copia directo al print-server al enviar a cocina y al
aceptar un pedido en línea → comanda DOBLE, y en la copia del iPad la bebida de un
paquete caía en el ticket de cocina (el iPad no sabe qué incluidos son bebida ni
manda `station`; eso lo resuelve el server con la categoría). Se quitó. Si falla
la impresión: reintentos del server + "Reimprimir" del Pase / `reprint-comanda`.

## Compilar/verificar la app de iOS

Usar las herramientas de XcodeBuildMCP en vez de `xcodebuild` a mano:
`session_show_defaults` primero, luego `build_sim` (compila sin correr) o
`build_run_sim` (compila + instala + corre en simulador). Requiere que
`xcode-select` apunte a un Xcode.app completo (no solo Command Line Tools) —
si falla `xcodebuild -version`, pedirle al usuario que corra
`sudo xcode-select -s /Applications/Xcode.app` con el prefijo `!`.

**Probar en local sin tocar producción:** `api-server/.env` apunta a la DB de
PROD. Para pruebas: `./api-server/dev-local.sh`, que carga primero
`api-server/.env.local` (gitignored) con `DATABASE_URL` del branch de Neon
`dev-local` (proyecto `BRUMA_BD`, copia de `production`; se recrea/resetea con
`neonctl branches reset dev-local --parent`), Stripe dummy y WhatsApp/Mailgun
vacíos (no-op). **Gotcha:** el `DATABASE_URL` de Neon trae `&channel_binding=`
— sin comillas, `source` lo corta en el `&`, la variable queda sin definir y
dotenv cae al `.env` de PROD sin avisar (ya pasó: comandas de prueba llegaron
a cocina y al Pase). Por eso va entre comillas y `dev-local.sh` se niega a
arrancar si la URL no es la del branch. La app elige ambiente con el `return` manual de
`AppEnvironment.current` (`Config/Environment.swift`; `.development` =
`MacBook-Pro-de-Inaki.local:4000`/`:3003`) — el usuario corre todo desde
Xcode y prefiere ese switch a mano, no launch arguments. En `.development`
las dos apps muestran el letrero naranja "LOCAL · PRUEBAS" arriba
(`Styles/LocalBackendBadge.swift`): sin letrero = estás en PROD (ya se coló
una comanda de prueba a cocina y al Pase así). No hace falta Docker/OrbStack:
los dos `dev-local.sh` corren con Node directo.
Impresión local: `./print-server/dev-local.sh` (puerto 3003,
`print-server/.env.local`) contra las impresoras reales — tickets
`192.168.0.151`, cocina `192.168.0.107` (las reporta `GET /health` del
print-server de prod, `192.168.0.152:3001`; los defaults del código están
viejos). Sale papel de verdad.

**Los diagnósticos de SourceKit que aparecen automáticamente tras cada
Edit/Write en este proyecto son frecuentemente ruido/incorrectos** (falsos
"Cannot find type X in scope" en archivos de un target multi-compartido,
antes de que el índice recompile). Solo confiar en la salida real de
`build_sim`/`xcodebuild` como señal de verdad.

## Base de datos: migraciones

Esta DB (Neon) se aprovisionó históricamente con `db:push`/SQL manual, no con
`drizzle-kit migrate` — la tabla de tracking `drizzle.__drizzle_migrations`
está vacía/desincronizada del historial real. Correr `npm run db:migrate` a
secas intenta reproducir TODO el historial de migraciones desde la 0000 y
falla en el primer statement ("type/relation already exists"). Para agregar
schema nuevo: `npm run db:generate`, revisar el SQL generado (puede traer
drift de columnas/tablas que ya existen en la DB real pero nunca se
"migraron" formalmente — hay que recortar esas líneas), y aplicar solo los
statements realmente nuevos directo contra `DATABASE_URL` (p.ej. un script
Node con `@neondatabase/serverless`), no con `db:migrate`.

## Modo Práctica (Bruma POS Mobile)

Deja que cualquier empleado practique comandar con el flujo REAL (mismo
catálogo, asientos, tiempos, impresión y Pase) sin afectar caja. Botón
"🎓 Práctica" en el header de `ComandasTableGridView.swift` (Mobile). Diseño
clave: la orden usa una **mesa oculta real** (`tables.number = 'PRACTICA'`,
`active = false`, creada una sola vez por `scripts/add-is-practice.ts` /
`drizzle/manual_is_practice.sql`) en vez de un `tableId` inventado — un id
falso truena por FK real a `tables`, y omitir `tableId` por completo hace que
la orden caiga en el bucket de "para llevar" y aparezca como fantasma en las
pantallas reales de todos los dispositivos. Al ser `active = false` nunca
sale en el grid de Mesas (ahí y en TableMapView el filtro ya es
`.filter { $0.active }`), pero como es una fila real de verdad, el resto del
flujo (`handleSendToKitchen`, impresión, Pase) no necesita ningún caso
especial.

`POSViewModel.isPracticeMode` (compartido, default `false`, inofensivo en
iPad) es el único flag: en `handleSendToKitchen` agrega `isPractice: true` al
body de `createOrder`; `handleBackToTables` lo resetea a `false` (red de
seguridad para que no se cuele en una orden real después). `orders.is_practice`
(boolean, default false) viaja desde ahí hasta impresión (`kitchenPrint.ts` →
`print-server/server.js`, letrero "MODO PRACTICA" arriba de todo en la
comanda física) y hasta BRUMA_Dispatch (`Order.isPractice` → `OrderBatch.isPractice`
→ franja morada en `BatchCardView`). Pagar una orden de práctica está
bloqueado server-side (`POST /orders/:id/pay` en `orders.ts`) como defensa
extra, además de excluirse de las queries de corte/`dashboard/stats` (ver
gotcha de "dos copias de schema" abajo). Se auto-borran solas
(`cleanupPracticeOrders` en `orders.ts`, cron cada 30 min en `index.ts`,
retención de 2h) — `order_items` se va con `onDelete: cascade`.

**Gotcha — `orders` tiene DOS copias de schema que hay que mantener en
sync a mano:** `lib/db/schema.ts` (la usa el panel Next.js `app/`) y
`api-server/src/schema.ts` (la usa el backend Express, conexión a Neon
separada). No hay una sola fuente de verdad — cualquier columna nueva en
`orders` se agrega a los dos archivos o el panel y el backend divergen en
silencio. Mismo patrón aplica a las queries de caja/reportes: existen
copias espejo entre `api-server/src/routes/cash-register.ts` y
`app/api/cash-register/[id]/{corte,close}/route.ts` — un filtro nuevo (como
`is_practice`) hay que replicarlo en ambos lados.

## Lista de espera (Bruma POS iPad)

Tab "Espera" (`Views/Waitlist/`, `ViewModels/WaitlistViewModel.swift`, solo target
POS), visible para cualquier rol, **tag 5** (las admin son 2–4: el
`onChange(of: employeeRole)` de `MainTabView` solo saca de 2...4). Tabla
`waitlist_entries` + `order_items.delivered_at` + `restaurant_settings.waitlist_cleaning_min`,
todo en `drizzle/manual_waitlist.sql` (correr ANTES de desplegar: api-server y
dashboard leen todas las columnas de `order_items`). Rutas `routes/waitlist.ts`.
El VM es `WaitlistViewModel.shared` (no `APIService`, que es compartido con Mobile),
optimista (ids `local-…`), sync por socket `waitlist:updated` → `NotificationCenter`.

**Estimado = MÍNIMO aproximado, nunca exacto** (decisión del dueño). Todo el cálculo
vive en `api-server/src/lib/waitlistEstimate.ts`; el iPad solo lo muestra (redondeado
hacia abajo a 5 min). Fuente de verdad: lo que lleva cada mesa vs. el **p25** histórico
(entra la orden → venta en caja, 60 días, por personas) + minutos de limpieza (Ajustes
del iPad, global, default 5). Mesa pasada de su tiempo = solo limpieza. El Pase
(`delivered_at`, lo ponen `batch-ready`/`batch-unready`) **solo ajusta** ±10 min y se
activa solo cuando hay ≥20 órdenes con todo marcado. "Pasó" de la lista **nunca entra
al cálculo** (se les olvida marcarlo): solo a métricas, y solo si es `reliable` (hay una
orden de mesa abierta de −10 a +20 min de esa hora). Mesas por grupo (6 mesas de 4):
1–5 = 1, 6–10 = 2, 11–15 = 3, 16–25 = 4; más de 25 no se recibe — la regla está dos
veces: `tablesNeeded` (TS) y `WaitlistViewModel.tablesNeeded` (Swift).
Recordatorio de "Pasó": dentro del diálogo "¿Cuántas personas?" al abrir mesa libre
(`WaitlistGuestPicker`; elegir el grupo llena las personas y al Confirmar marca Pasó).
Un banner encima no sirve: ese diálogo es `.sheet` y lo tapa.
**Gotcha de hojas nativas en iPad (iOS 26):** una `.sheet` de más de ~640 pt de alto
cambia de material y el vidrio sale verdoso/plano (medido: 490/570/610 = vidrio gris
`(17,18,20)`; ~664 = verde `(20,25,18)`, con el mismo contenido). No es un tint del
código. Por eso esa hoja tiene tope `WaitlistGuestPicker.maxTotalSheetHeight` (600);
las hojas con detent `.large` se ven así siempre. Tampoco metas rellenos de color
fuerte grandes dentro de una hoja de vidrio.
El botón "entregado" del POS (`PATCH /orders/:id/items/:itemId/deliver`) escribe
columnas que no existen (`status`, `deliveredAt` viejo): no guarda nada y no alimenta
el estimado; solo el Pase lo hace.

**Barra arriba del teclado (tab Espera):** es propia (`keyboardBar` en un `.overlay`),
NO `.toolbar(placement: .keyboard)` — esa la pega el sistema a las teclas y un
padding solo la engorda. Se coloca con coordenadas de pantalla (borde de arriba del
teclado − 12 pt). Tiene que ser overlay: como hijo del `ZStack` recorría la página
hacia arriba. Solo aparece si el teclado en pantalla mide > 200 pt (con teclado
físico no sale) y al bajar el teclado se suelta el foco.

**Métricas de cocina:** `GET /api/kitchen/metrics?from&to&station` (api-server,
`lib/kitchenMetrics.ts`) lo usan la tab Cocina del Pase y `/kitchen` del dashboard (que
le pega directo al api-server con `getApiUrl()`), así nunca difieren. Unidad = la
RONDA como el Pase (huecos de 30 s); tiempo = `delivered_at − created_at`; se ignoran
<0 o >90 min; la pausa no se descuenta. Datos desde el 18 dic 2026.

**Mesas unidas en Cards = una tarjeta** (`TableSelectionView.cardTables` /
`mergedMembers`), igual que `MergedTableChip` en el mapa.

## Login, numpad compartido, gate de caja y auto-relock (Bruma POS/Mobile)

**Numpad único:** `Styles/PinNumpadView.swift` (compartido, en
`membershipExceptions` de Mobile) es el único numpad de PIN de toda la app —
círculos `.flatCircleNeutral` 80x80, el mismo look que ya tenía el acceso a
Caja. Reemplazó 3 implementaciones independientes (`NumpadView` en
`LoginView.swift`, `ComandasNumpad` privado en `ComandasLoginView.swift`,
`pinNumpadButton` inline en `CashRegisterView.swift`). Cualquier pantalla de
PIN nueva debe reusar este componente, no reinventar el numpad. Sus teclas
disparan al TOCAR (`InstantKeyStyle`, `PrimitiveButtonStyle` con
`DragGesture(minimumDistance: 0)`), no al soltar, y llevan
`.contentShape(Rectangle())`: el `glassEffect` no cuenta para hit-testing, así
que sin eso solo el glifo era tocable y los taps rápidos se perdían. No lo
regreses a `.buttonStyle(.plain)`. También acepta **teclado físico** (Magic
Keyboard) con `HardwareKeyCapture`: una vista UIKit invisible que se vuelve primer
respondedor y lee `pressesBegan` (dígitos, Borrar = retroceso, Esc = limpiar); la tecla
en pantalla se ilumina al teclearla. NO regresarlo a `.focusable` + `onKeyPress`: en
iPad no recibía nada (iPadOS casi nunca da foco a una vista que no es campo de texto).
Con dos numpads (Caja + re-bloqueo encima) gana el último; al irse, el de abajo lo
recupera; tocar una tecla en pantalla le regresa el teclado a ESE numpad aunque un
campo de texto lo tuviera. Una pantalla de PIN nueva que use este componente lo hereda.

**`cashRegisterOpen` nunca baja a `false` por falla de red** (`refreshCashRegisterSilently`
regresa `nil` y no toca nada). Antes `try? … ?? false` lo dejaba "cerrada" con cualquier
timeout y solo el socket `cash_register:opened` la reabría: "Caja cerrada" hasta reiniciar
la app. Ahora `handleSendToKitchen` pregunta al servidor antes de negar (sin red manda igual;
el 409 del servidor manda), y `resyncAfterGap()` (reconexión de socket, app al frente, poll
de 60 s) re-sincroniza caja y mesa abierta.

**Cuenta cerrada en otro iPad:** `POST /orders/:id/items` y `/send-to-kitchen` responden 409
`ORDER_CLOSED` si la orden está cobrada/cancelada (`APIError.orderClosed`); antes un iPad con
la mesa abierta metía platillos a una cuenta cobrada (a cocina, sin cobrar). Si la mesa
abierta se queda sin cuenta activa y no la cerró este iPad (`APIService.markOrderClosedHere`
en pagar/cancelar/dividir), `handleOrderClosedElsewhere` conserva lo no enviado como cuenta
nueva o regresa a Mesas. `GET /tables` y `/tables/:id` corrigen una mesa `occupied` sin
cuenta activa (`healStaleOccupied`, salvo mesas unidas): la ocupación sale de
`tables.status`, no de las órdenes.

**Presencia entre iPads (`presence:set` → `presence:sync`, `sockets/events.ts`):** cada POS
manda la mesa abierta y la cuenta que cobra (`publishPresence`, solo cuando cambia); el
servidor reparte la lista completa a `room:pos`, en memoria, y la suelta al desconectarse o a
los 10 min. Tarjetas/mapa/iPhone muestran "Ana" o "Cobrando · Ana"
(`POSViewModel.presenceBadge`, se pasa como valor: los chips no observan el vm). **Bloqueo de
cobro:** si otro iPad cobra la cuenta abierta (`currentOrderPayingBy`), no se puede mandar a
cocina ni cobrar (lo mandado no entraría en ese cobro). `emitOrderPaid` / cancelada sueltan
el bloqueo.
**Lo capturado sin mandar se ve en vivo en los otros iPads de la MISMA mesa** (`cart:draft`):
cada iPad manda sus renglones no enviados (debounce 350 ms, solo si cambiaron) y el servidor
los reenvía SOLO a los sockets cuya presencia está en esa mesa (no a todos: es lo que más
pesa). Se muestran arriba con la MISMA tarjeta del carrito en modo solo lectura (gris, borde
punteado, sin toques): `RemoteDraftsSection` (`Styles/`, en `membershipExceptions`) pone el
encabezado animado y cada target pinta su renglón — iPad `CartItemRow(remoteChildren:)`
(los incluidos del paquete van por ese parámetro porque no están en `vm.cart`), iPhone
`ComandasCartItemRow(isRemote:)`. Editarlos o mandarlos desde otro iPad los duplicaría. Al mandarse
desaparecen de ahí y entran como platillos enviados por `order:updated`. La presencia lleva
latido cada 60 s (`resyncAfterGap`); sin él caducaba a los 10 min con el mesero en la mesa.
**"Liberar mesa" avisa aparte** (`table:release` → `table:released`): una mesa con platillos
capturados y SIN mandar no tiene cuenta en el servidor, así que la cancelación no le avisaba
a nadie. Quien la tenga abierta sale (`handleTableReleasedElsewhere`) y lo suyo sin mandar
queda como borrador.
Entrar a una mesa libre que otro iPad ya abrió (presencia + `guestCount`) no vuelve a
preguntar personas.
**`table:updated` va armado** (`tableSnapshot`: cuenta activa + unión, `enriched: true`) y el
iPad lo aplica sin pedir nada (`applyTableSnapshot`); antes cada iPad hacía ~3 GET por evento.
`order:paid` trae `tableId` y solo refresca la cuenta abierta o delivery si le toca.
**Primera ronda vista en otro iPad:** `POST /orders` NO emite `order:updated` (solo
`table:updated`); si el snapshot trae una cuenta distinta a la abierta en este iPad,
`applyTableSnapshot` la carga. Y `performSendToKitchen`, en la primera ronda de una mesa,
consulta si ya hay cuenta abierta y se suma a ella: antes se creaban DOS cuentas en la mesa.
**Cobrar cierra:** mesa o cuenta de empleado → `status = completed` y sus platillos pendientes
quedan `delivered_to_table` (sin `delivered_at`: métricas y estimado solo cuentan lo que el
Pase marcó). Para llevar NO (se cobra antes de prepararse). Las de empleado se quedaban
"preparing" para siempre: había 79 en prod (limpiadas el 19 dic 2026).
**Pase:** una ronda con pendientes que se va del board sin que el Pase la entregue sale en la
franja como "COBRADA" / "CANCELADA" (`order:paid` llega también a `room:dispatch`) o
"RETIRADA", sin Deshacer.

**Borradores (`CartDraftStore`) también en mesas con cuenta abierta:** se guarda solo lo NO
enviado (`pendingDraftItems`) y `handleSelectTable` lo re-agrega tras cargar la cuenta (lo lee
ANTES del `cart = []`, que con la mesa ya seleccionada lo borraría). Bloquear la sesión ya no
borra los borradores (antes `purgeDraftsOnLock` los tiraba todos, y la app se bloquea al irse
al fondo: cerrar/abrir la app perdía justo lo que se quería recuperar); caducan a las 8 h.

**Gate de caja movido de login a "enviar a cocina":** `handleOpenComanda()`
ya NO bloquea el login si la caja está cerrada (solo informa via banner) —
antes cortaba el flujo antes de llegar al PIN. El bloqueo real está en
`handleSendToKitchen` (`guard cashRegisterOpen || isPracticeMode`), y como
vive en código compartido aplica a POS y Mobile por igual. Hay un espejo
defensivo en el backend (`POST /api/orders` con `status:"preparing"` y
`POST /orders/:id/send-to-kitchen`, ambos en `orders.ts`) que devuelve 409
si no hay caja abierta, salvo `isPractice`. **Gotcha:** `cashRegisterOpen`
solo se seedea en `handleOpenComanda()` (login manual) o vía eventos de
socket (`onCashRegisterOpened`/`Closed`) — una sesión restaurada al
relanzar la app (`restoreSession()`) NO pasaba por ninguno de los dos, así
que quedaba en `false` para siempre tras un relaunch con sesión guardada;
`restoreSession()` ahora también llama `checkCashRegister()`.

**Auto-relock por inactividad (3 min), separado del dim de pantalla:**
`Styles/SessionLockMonitor.swift` (compartido) bloquea la pantalla actual
con un overlay de PIN tras 3 min sin tocar nada — a diferencia de un
logout, NO navega ni toca `currentScreen`/carrito/mesa seleccionada, así
que una comanda a medio armar sobrevive. Cualquier PIN de empleado válido
desbloquea (no tiene que ser el mismo que estaba activo) vía
`POSViewModel.handleRelockPinSuccess`, y ese empleado queda como operador
actual — el objetivo es puramente de trazabilidad: evitar que una sesión
abierta por horas le atribuya a un solo empleado todo lo que pasó en Caja.
Wireado en `ContentView.swift` (POS, excluye `customerDisplay`) y
`ComandasRootView.swift` (Mobile). Es un mecanismo aparte de `IdleMonitor`
(`IdleDimmer.swift`, dim de pantalla + reposo, exclusivo de POS/iPad) —
comparten la técnica de detección de toques a nivel ventana pero están
duplicados a propósito porque son features con alcance distinto.

**Bug de brillo pegado en bajo — causa real:** `IdleMonitor.savedBrightness`
se inicializaba leyendo `UIScreen.main.brightness` tal cual. En un iPad de
kiosko (una sola app corriendo, nada más resetea el brillo del sistema),
matar/relanzar la app mientras la pantalla ya estaba atenuada hace que el
siguiente arranque lea el brillo ya en ~0, y ese valor queda congelado como
objetivo de restauración — `wake()` "restauraba" fielmente a ese 0. Fix:
`IdleMonitor.sanitize(_:)` aplica un piso (`> 0.15 ? valor : 1.0`) en toda
lectura de `UIScreen.main.brightness` que se vaya a usar como restauración.

**Auditoría de "quién comandó/cobró qué":** reusa la tabla `auditLog` ya
existente (sin columnas nuevas en `orders`/`order_items`) con dos acciones
nuevas — `order.sent_to_kitchen` (`orders.ts`, tanto en `POST /api/orders`
para la primera ronda como en `POST /orders/:id/send-to-kitchen` para
rondas siguientes de una orden existente) y `order.paid` (en `pay` y
`pay-split`). `POST /orders/:id/send-to-kitchen` ahora acepta
`employeeId`/`itemNames`/`itemCount`/`course` en el body porque
`order_items` no tiene timestamp de "cuándo se mandó esta ronda" — es la
misma limitación que ya tenía `printComanda`. Lectura desde el dashboard:
`GET /api/audit-log` (Next.js, `app/api/audit-log/route.ts`, lee
directo de `lib/db/schema.ts` — no tiene espejo en `api-server` porque nada
más lo consume), panel "Auditoría" en `/cash-register`.

## Dashboard Next.js: base común

- **Hora de CDMX en todo, sin depender de la zona del proceso.** La DB guarda
  `timestamp` SIN zona en UTC. Los Dockerfile (dashboard y api-server) fijan
  `ENV TZ=America/Mexico_City`, así que en prod `new Date().setHours(0)` SÍ da
  medianoche de CDMX — pero no lo asumas: en SQL se agrupa con
  `col AT TIME ZONE 'UTC' AT TIME ZONE 'America/Mexico_City'`, los rangos de
  día con `cdmxDayStart/End`, y en pantalla se formatea con `lib/time.ts` (zona
  fija, no la del navegador ni la del server).
- **Navegación = `lib/nav.ts`**, única lista de páginas: la leen la barra
  lateral, el título del header (`AppHeader`) y la búsqueda ⌘K
  (`components/command-menu.tsx`). Página nueva → se agrega solo ahí.
- La búsqueda ⌘K precarga el buscador de una página con `?search=` vía
  `useSearchSeed(setSearch)` (`lib/use-search-seed.ts`); usa `window` y un
  evento, NO `useSearchParams`, que exige `<Suspense>` en páginas cliente y
  rompe el build.
- Ancho: el layout del dashboard centra todo con `max-w-7xl`; solo los editores
  de flujos (`/flows*`, `…/flow`) van a todo lo ancho. Las páginas NO ponen su
  propio `max-w`/padding de página (excepto vistas angostas a propósito, como
  el detalle de orden con `max-w-5xl`).
- **Tablas anchas:** `SidebarInset` y `<main>` del layout llevan `min-w-0`. Sin
  eso el inset (hijo flex) crecía al ancho de su contenido: una tabla ancha
  sacaba toda la página de la pantalla y al hacer scroll se metía bajo la
  sidebar. Una `<table>` cruda va dentro de un `div.overflow-x-auto` (el
  `Table` de `components/ui/table.tsx` ya lo trae); nunca dentro de un
  contenedor con `overflow-hidden` solo, que la recorta.
- Selector de platillos en línea: `components/catalog-picker.tsx` (Promociones y
  Notas rápidas). Guarda refs `productId` / `productId::variante` + categorías
  completas; quien solo guarda refs (notas rápidas) pasa por `expandSelection`.
- Un descuento ya usado no se puede borrar (`orders.discount_id` sin ON DELETE):
  `DELETE /api/discounts/:id` responde 409 y la UI ofrece apagarlo.
- Logos: `components/bruma-logo.tsx` (`horizontal` / `isotipo` / `full`). Los SVG de
  `public/logos` son blancos: se pintan como máscara con `bg-current`, así que el
  color sale de `text-*` (no uses `<img>` o desaparecen en tema claro). Favicon =
  `app/icon.svg` + `favicon.ico` + `apple-icon.png`, generados del isotipo.
- Encabezado de página: `components/page-header.tsx` (eyebrow = sección de la
  navegación). No armar `<h1>` a mano en páginas nuevas.
- Inicio (`/dashboard`) lee `GET /api/dashboard/stats`. "Venta" = misma
  definición que el Corte del api-server: `subtotal` sin propina (o
  `total − tip`). El día de una venta es el de la CAJA donde se cobró
  (`orderDay`), no `createdAt`: `orders` no tiene `paid_at` y un consumo de
  empleado viejo cobrado hoy entra al corte de hoy. Los conteos de platillos excluyen hijos de paquete,
  cortesías y anulados.
- Historial de órdenes (`/orders/history`): dos vistas que NUNCA se combinan
  (decisión del dueño): lista a pantalla completa → clic → la lista se oculta y
  se abre el detalle (items a la izquierda, pago/acciones a la derecha). Sin
  modal; `?order=<id>` compartible, Esc regresa a la lista conservando el
  scroll (el scroll vive en `<main>`, no en `window`), ←/→ anterior/siguiente. Las tarjetas de items imitan
  el carrito del POS (`_components/order-items.tsx`: incluidos de paquete
  dentro del padre, modificadores de `customModifiers`, notas, asientos) y para
  eso `GET /api/orders` regresa `parentItemId`, `packageLabel` y `payments`.
  Editar pago usa `POST /api/orders/:id/payment-details` (como la Caja), NO el
  `PATCH` crudo que no recalcula la transacción ni deja auditoría.
- Platillos: lista en `/inventory/products`, detalle en su pantalla
  `/inventory/products/[id]` (`new` = alta). `products.menuImages` llega de la
  API como TEXTO JSON, no arreglo: usa `parseMenuImages`/`productThumb`
  (`_components/shared.ts`); indexar el string pedía la imagen a la URL "[".
  La portada (`menuImages[0]`) es la miniatura. `POST /api/products` NO guarda
  fotos/video/visible-en-web y `PUT` exige el platillo completo (también
  ignora `groupId`): el alta hace POST y luego PUT. La imagen del POS
  (`image_url`) ya se sube al CDN (`/api/menu/upload`); el `/api/upload` viejo
  la guardaba como base64 dentro de la DB.
- El login NO tiene `<Toaster>` (solo vive en el layout del dashboard): ahí los
  errores van en línea, no con `toast`.
- Local: `./dev-dashboard.sh` (puerto 3010) usa `.env.development.local`
  (branch `dev-local`, api-server local). Next carga ese archivo solo en
  `next dev`. **`getApiUrl()` cae a la API de PROD si falta
  `NEXT_PUBLIC_API_SERVER_URL`.**

## Proveedores (dashboard Next.js) — quién nos vende qué y cuánto le debemos

Tab "Proveedores" (`app/(dashboard)/suppliers/`), 100% en el dashboard Next.js
— no toca `api-server` ni las apps iOS. Tablas `suppliers` y `supplier_items`
(`lib/db/schema.ts`, migradas a mano con `scripts/add-suppliers.ts`, mismo
patrón de `db:push` manual que el resto de la DB). `supplier_items` es SIEMPRE
a nivel producto/variante concreto (`productId` + `variantName` nullable +
`costPrice`) — asignar "categoría completa" desde la UI (reusa
`components/promotion-product-picker.tsx`, el mismo picker de promociones) es
solo una forma de captura masiva que EXPANDE la categoría a una fila por
producto/variante en el momento (`sourceCategoryId` queda solo como
trazabilidad/agrupación visual, nunca se lee para el cálculo). Si después se
agrega un producto nuevo a esa categoría, NO aparece solo — hay que tocar
"Resincronizar categoría" en el detalle del proveedor.

**Qué día cuenta una venta para el proveedor:** la fecha de apertura de la orden,
EXCEPTO cuentas de empleado (`source='employee'`), que cuentan el día en que se
**pagaron** (primera venta `sale` en `cash_register_transactions`; `orders` no
tiene `paid_at`). Esas cuentas se quedan abiertas días/semanas (hay una de 42) y
con la fecha de apertura su consumo caía en periodos viejos. Solo cuentan órdenes
cobradas; no depende de que la caja esté cerrada.

**Rangos de fecha = días de CDMX.** `calculateSupplierTotals` recibe
`"YYYY-MM-DD"` y los convierte con `cdmxDayStart/cdmxDayEnd` (`lib/time.ts`).
Antes hacía `new Date("…T23:59:59")` sin zona, que solo es correcto porque el
contenedor fija `TZ=America/Mexico_City`; en cualquier proceso en UTC cortaba el
último día a las 5:59 pm. Ahora no depende de la zona del proceso.
Las tres páginas usan el mismo `PeriodPicker` (`suppliers/_components/period.tsx`,
semana de lunes a domingo) y recalculan solas; la lista enlaza al detalle y al
consolidado con `?from&to` para conservar el periodo.

**No-traslape es a nivel aplicación, no constraint de DB**
(`lib/suppliers/overlap.ts`, `findSupplierItemConflict`): un producto/variante
no puede estar asignado a más de un proveedor activo. Asignar el producto
completo (`variantName: null`) choca contra CUALQUIER fila existente de ese
`productId` (sea variante específica o el producto completo de otro
proveedor) — evita traslapes parciales. Verificado en producción: al asignar
una categoría dos veces (o a dos proveedores) el segundo intento se salta
correctamente y reporta a quién ya pertenece cada producto.

**El calculador confirma en producción que `order_items.productName` de una
variante es exactamente `"${product.name} - ${variantName}"`** (sin invertir,
sin prefijo de categoría — la inversión de `comandaItemName()` en
`kitchenPrint.ts` es solo cosmética para la comanda impresa). El join de
ventas por rango de fechas (`lib/suppliers/calculate.ts`, función pura
`calculateSupplierTotals` — NO vive en la route handler para poder llamarse
directo desde dos endpoints distintos, ver gotcha de self-fetch abajo) usa
siempre `orderItems.productId` y, si hay `variantName`, además filtra por ese
string exacto — probado contra ventas reales de "Espresso - Doble/Sencillo".

**Dos modelos de pricing por línea** (`supplierItems.pricingType`:
`"fixed_cost"` | `"percentage"`): el original es costo fijo por unidad
(`costPrice`); el segundo es para productos donde el proveedor no vende un
insumo a costo fijo sino que se reparte lo vendido (ej. "los cafés de Bruma:
nosotros nos quedamos 10%, el proveedor se lleva el resto") —
`businessCutPercent` guarda el % que se queda EL NEGOCIO, y
`calculateSupplierTotals` calcula `lineTotal = revenue * (100 -
businessCutPercent) / 100` usando `SUM(order_items.subtotal)` del rango en
vez de `quantitySold * costPrice`. Configurable por línea individual (select
+ input en el detalle del proveedor) o de un jalón para todo un grupo/categoría
con "Aplicar % a todos".

Impresión: ticket térmico vía print-server (`POST /print-supplier`, calcado
de `/print-corte`) Y PDF vía **Chromium headless (Puppeteer)** — ambos leen
del mismo builder (`lib/suppliers/print-data.ts`, función `buildSupplierPrintData`)
para que ticket y PDF nunca diverjan en las cifras. Alcance: proveedor
completo, una categoría dentro de un proveedor, o consolidado de todos los
proveedores (`/suppliers/all`).

**El PDF es HTML/CSS real renderizado por un browser, no dibujado a mano.**
Se probó primero con `jsPDF` (texto/líneas dibujados con primitivas) y el
resultado no se parecía en nada al mockup de diseño aprobado — tipografía,
colores y layout de un documento real no son razonables de replicar a mano
con `doc.text()`/`doc.line()`. Se probó después `jsPDF.html()` +
`html2canvas` corriendo en el browser del cliente, pero se abandonó también
en favor de generarlo 100% server-side. Arquitectura final:
`lib/suppliers/invoice-html.ts` (`buildInvoiceDocumentHtml`) es el ÚNICO
lugar con el HTML/CSS del invoice (mismo diseño del mockup: Fraunces+Inter,
paleta teal+gold, tabla agrupada por categoría con subtotales, status pill);
`app/api/suppliers/pdf/route.ts` (GET, `?scope=&supplierId=&categoryId=&dateFrom=&dateTo=`)
llama a `buildSupplierPrintData` (mismo builder que el ticket), arma el HTML,
lo manda a un Chromium headless vía Puppeteer (`lib/suppliers/pdf-browser.ts`,
`puppeteer-core` — NO el paquete `puppeteer` completo, para no arrastrar su
propio Chromium bundleado en el output `standalone` de Next) y devuelve
`page.pdf()` con `Content-Disposition: attachment`. El botón "Descargar PDF"
del dashboard ya NO genera nada en el cliente — solo navega a esa URL
(`window.location.href`), el navegador hace la descarga solo por el header.

**Chromium vive en el contenedor, no en `node_modules`:** el `Dockerfile`
(stage `runner`, `node:22-slim`) instala `chromium` vía `apt-get` y setea
`ENV PUPPETEER_EXECUTABLE_PATH=/usr/bin/chromium` — `puppeteer-core` apunta
ahí (`lib/suppliers/pdf-browser.ts` también prueba rutas típicas de
Chrome/Chromium en Mac/Linux como fallback para poder probar en local sin
Docker). El browser se lanza una sola vez y se reusa entre requests
(`getBrowser()`, singleton a nivel de módulo) — el server de Next corre de
forma larga bajo Docker Compose, no es una función serverless de un solo uso,
así que relanzar Chromium en cada PDF sería lento e innecesario.
`page.setContent()` no soporta `waitUntil: "networkidle0"` en esta versión de
`puppeteer-core` (tira error de tipos) — se usa `waitUntil: "load"` +
`await page.evaluate(() => document.fonts.ready)` explícito, porque las
Google Fonts (`@font-face`) no bloquean el evento `load` y sin ese `await` el
PDF sale con la fuente de respaldo en vez de Fraunces/Inter.

**Gotcha ya corregido — nunca pegar un blob base64 grande a mano dentro de un
archivo de código:** una versión intermedia traía el logo BRUMA incrustado
como literal base64 (~15KB) directo en un archivo `.ts`. Al transcribirlo se
corrompió a la mitad (quedó en ~10KB, un PNG inválido) sin que ningún
linter/build lo detectara — compila perfecto porque sigue siendo un string JS
válido, solo truena en runtime al decodificar la imagen. Fix: el logo se
subió una sola vez a R2 (`assets/bruma-logo.png`, público en
`https://cdn.cocinabruma.com.mx/assets/bruma-logo.png`, mismo bucket/CDN que
ya usa `app/api/menu/upload/route.ts`) y `buildSupplierPrintData` lo trae con
`fetch()` server-side, sin ningún base64 hardcodeado en el repo. Regla
general: un asset binario (logo, ícono) siempre se sube a R2 y se referencia
por URL, nunca se pega como base64 en un archivo `.ts`/`.tsx`.

**Gotcha ya corregido — self-fetch entre route handlers de Next.js es
frágil:** una versión intermedia de `print-data` llamaba a
`fetch(new URL("/api/suppliers/calculate", request.url))` para reusar el
cálculo. En producción eso murió con `ERR_SSL_WRONG_VERSION_NUMBER` (un route
handler haciéndose fetch a sí mismo por HTTP(S) depende de cómo esté
desplegado el server, y no es confiable). Fix: la lógica vive en
`lib/suppliers/calculate.ts` como función pura (`calculateSupplierTotals`),
llamada directo (sin red) desde `calculate/route.ts`, `print-data.ts` y
`pdf/route.ts`. Regla general: si varias route handlers de Next.js necesitan
la misma lógica, extraerla a una función en `lib/`, nunca hacer que un
handler le pegue por HTTP a otro handler del mismo proceso.

**Gotcha del entorno: `scripts/*.ts` que usan `import { config } from
"dotenv"` no corren tal cual con `npx tsx`/`pnpm exec tsx` en este repo** —
pnpm con node_modules estricto no expone `dotenv` (es dependencia transitiva
de otro paquete, no está declarada directo), así que `Cannot find module
'dotenv'` truena incluso para scripts viejos que ya usaban ese patrón. Para
correr una migración manual: o se lee `DATABASE_URL` de `.env` a mano con
`fs.readFileSync`+regex en un `.mjs` temporal (sin pasar por `dotenv`), o se
soluciona el phantom-dependency de raíz agregando `dotenv` como dependencia
real del proyecto — no asumir que `npx tsx scripts/x.ts` simplemente funciona.

## Compras y gastos (Hermes vía WhatsApp)

Hermes lee el grupo de WhatsApp y registra cada compra con
`POST /api/expenses` en **api-server** (`routes/expenses.ts`), auth por llave
compartida `EXPENSES_API_KEY` (`Authorization: Bearer <llave>` o `X-API-Key`);
sin la env var el endpoint responde 503 (cerrado, nunca abierto por omisión).
`GET /api/expenses` con la misma llave existe para que Hermes conteste "¿cuánto
llevamos?". Idempotente por `expenses.source_message_id` (UNIQUE): un reintento
del mismo mensaje responde 200 + `duplicate:true`. El borrado desde el dashboard
es soft delete (`deleted_at`) justamente para que la fila conserve su
`source_message_id` y un reintento no la resucite. Vista en `/expenses`
(Next.js, rutas propias en `app/api/expenses`, sin auth como el resto de
`app/api/*`). La categoría se adivina por palabras clave con
`lib/expenses/categories.ts`, que tiene **espejo a mano** en
`api-server/src/lib/expenseCategories.ts`. Tabla creada con
`drizzle/manual_expenses.sql` (ya aplicada en Neon).

La página de gastos hace TODA su aritmética de fechas en CDMX: redefine arriba
las funciones de date-fns con `{ in: tz("America/Mexico_City") }`
(`@date-fns/tz`), y el input de fecha se interpreta como hora de CDMX
(`fromLocalInput`). No importes `startOfDay`/`format` directo de date-fns ahí.

Excel: `GET /api/expenses/export?from&to&tz` (`exceljs`, server-side) exporta
el mismo rango `[from, to)` que está viendo la vista. Recibe `tz` (la página manda
`America/Mexico_City` fijo) porque Excel no tiene zonas horarias: las fechas se
escriben como hora de pared local (`wallClock`), si no un gasto de las 9 pm
saldría con la fecha del día siguiente.

## Pase de lealtad en el POS: lectura y canje de premio

Se lee en el **menú de la mesa (carrito) → Pase de lealtad** (`Views/LoyaltyPassDialog.swift`,
cámara dentro del modal); la pantalla de cobro solo muestra un indicador. El
pase se liga a la orden en el servidor (`PATCH /orders/:id {loyaltyCardId}` vía
`POSViewModel.linkLoyaltyCard`) y se restaura al volver a la mesa (`didSet` de
`currentOrderId` → `syncLoyaltyCardWithOrder`); los sellos se siguen sumando al
cobrar como antes.

Canjear premio = `CartAdminAction.reward`: se elige UN platillo del carrito
(sin PIN, con confirmación). Solo aplican los productos con
`products.loyalty_eligible` (switch "Premio de lealtad" en el detalle del
platillo del dashboard); los demás se atenúan. Ya guardado →
`POST /api/order-items/:id/loyalty-reward` (descuenta el premio de forma
atómica, rechaza no marcados, parte el renglón si trae varias unidades, deja
`is_guest` + `loyalty_reward`, liga la tarjeta y recalcula). Sin enviar → se
canjea con `/loyalty-cards/:id/redeem` y el renglón viaja con `loyaltyReward`
al mandarlo. `loyalty_reward` solo distingue premio de cortesía (tarjeta dorada
+ chip "Premio"); para cobro y reportes sigue contando como cortesía.
Deshacer: mantener presionada la tarjeta dorada → "Eliminar canje"
(`POSViewModel.undoLoyaltyReward`). Guardado → `DELETE
/api/order-items/:id/loyalty-reward` (vuelve a cobrarse y devuelve el premio
al pase ligado a la orden); sin enviar → `POST /loyalty-cards/:id/restore-reward`.
El renglón partido por el canje NO se vuelve a juntar con el original.
**Premio como % de descuento** (la otra opción del modal del pase): `POST/DELETE
/api/orders/:id/loyalty-discount` guarda el % en `orders.loyalty_discount_pct`
(persiste al volver a la mesa; `syncLoyaltyCardWithOrder` lo restaura) y en el
POS se aplica como `selectedDiscount` con id `"loyalty-reward"`, así lo cobran
todos los métodos de pago sin tocar `payOrder`. El monto se calcula al cobrar.
Requiere orden guardada (sin `currentOrderId` no se ofrece). El % se configura en
`/loyalty` → "Premios" (`restaurant_settings.loyalty_discount_pct`, SQL crudo
como `wallet_season`, default 6). `pay`/`pay-split` solo guardan `discountId`
si es UUID: el POS manda ids sintéticos. SQL:
`drizzle/manual_loyalty_discount_reward.sql`, también ANTES de desplegar.
`createOrUpdateGoogleWalletObject` va en cola por tarjeta y relee la fila de la
DB antes del PUT: con la foto que recibía, canjear y deshacer seguidos dejaba el
pase de Android con el valor viejo si el primer PUT terminaba al último.
Columnas: `drizzle/manual_order_item_loyalty_reward.sql` — **correr ANTES de
desplegar** api-server/dashboard: ambos leen todas las columnas de `products` y
`order_items` y sin ellas truenan las consultas.

## Tarjetas de lealtad (Apple/Google Wallet): cambiar el diseño

El arte original vive en `api-server/public/pass-assets/` (las copias en
`public/` y `certs/` de la raíz son del backend Next viejo, ya no las sirve
nadie): `logo*.png` (logo ancho arriba en Apple, 320×100 @2x),
`sello@2x.png`/`sello_vacio@2x.png` (la franja de Apple y la hero image de
Google se generan con sharp a partir de esos dos) y `google-logo.png` opcional
(cuadrado; Google lo recorta en círculo; si no existe se usa
`cdn.cocinabruma.com.mx/logo.png`). **Temporadas:** carpeta
`pass-assets/seasons/<nombre>/` con solo los archivos que cambian; lo que falte
cae al original (`lib/pass-assets.ts`, único lugar que resuelve rutas).
Existen `spooky` (Día de Muertos) y `navidad`; sus fuentes editables están en
Figma, página "Wallet · Temporadas" (sello 180/90, vacío = mismo sello en
grises, logo 320×100/160×50 sobre fondo blanco). La
activa está en `restaurant_settings.wallet_season` (`drizzle/manual_wallet_season.sql`),
leída con SQL crudo y **fuera del schema de Drizzle a propósito**: si la
columna faltara, `findFirst()` de esa tabla tumbaría los pedidos en línea.
La temporada es global: una tarjeta que no se refresque la toma en su próximo
sello.

Cambiar archivos + deploy NO actualiza las tarjetas instaladas: Apple solo baja
de nuevo un pass si su `updatedAt` es más nuevo que su último sync **y** le
llega un push. Botón "Actualizar Tarjetas" en `/loyalty` →
`POST /api/loyalty-cards/refresh-all` (`cardIds?`, `season?`): fija la
temporada, sube `updatedAt`, manda push a los dispositivos de esas tarjetas y
regenera los objetos de Google en segundo plano (sin crear los que el cliente
nunca guardó).

El detalle de cliente en `/loyalty` dibuja una réplica del pass de Apple
(`components/apple-pass-preview.tsx`, mismos campos y misma geometría de la
franja) con imágenes de `GET /api/wallet/assets/:file` (api-server, resuelve la
temporada activa). Si cambias el acomodo en `apple-pass.ts`, cambia la réplica.

**El api-server es el ÚNICO que genera passes.** Next tenía copias completas
(`app/api/wallet/pass/[id]`, `app/api/wallet/google-pass/[id]`,
`lib/google-wallet.ts`) con sus propios assets: las tarjetas nuevas salían sin
temporada y cada sello puesto desde una ruta Next re-renderizaba la de Android
con los sellos originales. Ahora las dos rutas son redirect 307 al api-server
(las siguen usando QRs y passes ya emitidos) y
`lib/google-wallet.ts` solo llama `refresh-all` con ese `cardId`. No vuelvas a
generar un pass del lado de Next.

**Promociones a Android:** `sendGoogleWalletMessage` usa `addMessage` con
`messageType: "TEXT_AND_NOTIFY"` (Google notifica máximo 3 por tarjeta cada 24h;
los demás quedan en la tarjeta sin aviso). El PUT del objeto va ANTES del
`addMessage`: un PUT sin `messages` borraría el mensaje recién agregado. En
Apple la notificación sale del back field `latestMessage` con
`changeMessage: "%@"` al recargar el pass.

## Registro de lealtad = web pública

Vive en el repo de la web: `cocinabruma.com.mx/lealtad` (registro + login) y
`/lealtad/tarjeta?c=<barcode>` (el sitio es estático: el código va en query, no
en ruta dinámica). Consulta el api-server: `POST /api/loyalty/register`,
`POST /api/loyalty/login` (copia fiel de las rutas Next viejas; distintas de
`POST /loyalty-cards`, que es el alta del dashboard) y `GET /api/loyalty/search`.
En admin ya no existe: `proxy.ts` manda `/loyalty/register` y `/loyalty/card/*`
al dominio público, y `/loyalty` (panel de Clientes Frecuentes) solo con sesión;
sin sesión también redirige al registro público.

## Encuesta de satisfacción (QR en el ticket de cuenta)

Página pública `cocinabruma.com.mx/encuesta` en el repo de la web
(`bruma-nextjs/src/app/encuesta/`, estático: el `?o=<orderNumber>` del QR se
lee en el cliente). Guarda con `POST /api/surveys` (api-server,
`routes/surveys.ts`, público, rate-limit en memoria por IP) en
`survey_responses` (`drizzle/manual_survey_responses.sql`, en las dos copias
del schema). El QR va SOLO en el ticket del botón de imprimir cuenta (iPad
`CartView`, Mobile "Imprimir Cuenta"): `handlePrint(includeSurvey: true)` →
`survey: {url, displayUrl}` → `surveyFooter` en `print-server` (`/print`). El
ticket al cobrar (`handlePrint(paymentMethod:)`), el pre-ticket y el PDF no lo
llevan. El QR se imprime como imagen raster (lib `qrcode` + el mismo
`imageToEscPosBitmap` del logo). Sin corazón 💛: como texto no existe en
WPC1252 y como imagen chica la térmica lo imprimía como un cuadro negro.

Resultados en el dashboard: `/surveys` (`app/(dashboard)/surveys/page.tsx`,
lee `GET /api/surveys` de Next). La tendencia es promedio móvil de 7 días: el
promedio de un solo día con pocas respuestas brinca demasiado. La barra del NPS
usa una paleta divergente propia (naranja/gris/azul, validada claro y oscuro);
no la cambies por el rojo `--destructive`, que es de estados.

## Stripe: test vs live

`customer_stripe_accounts.stripe_customer_id` no es válido entre modo test y
modo live de Stripe (son cuentas distintas) — si se cambia la llave (p.ej. al
pasar a producción), los customers guardados quedan huérfanos y cualquier uso
truena con `No such customer`. Ya hay auto-cura para esto:
`getOrCreateStripeCustomer` en `api-server/src/routes/payment-methods.ts`
valida el customer contra Stripe antes de usarlo y lo recrea (actualizando la
fila) si ya no existe. Si aparece ese error de nuevo, típicamente es porque
falta actualizar la publishable key del lado del frontend (ver nota de la web
pública arriba), no porque falte volver a aplicar este fix.

## Mercado Pago (terminal Point)

La cuenta dueña de la terminal es `FGAFHDCBE67380` (user id `3303925845`); si
`GET https://api.mercadopago.com/users/me` con `MERCADOPAGO_ACCESS_TOKEN` dice
`CHAVA_ME`, es el token equivocado (cuenta personal, sin cobros de terminal). Los
cobros de terminal salen de `/v1/payments/search` con
`point_of_interaction.type = "POINT"`. No hay endpoint del "resumen" que imprime la
terminal. Plan guardado (sin empezar) de terminal integrada para pedidos para llevar:
`docs/TERMINAL_MP_PLAN.md`.

## WhatsApp (notificaciones de pedidos + auto-respuesta)

`api-server/src/lib/whatsapp.ts` manda plantillas aprobadas de Meta Cloud API en
5 momentos del pedido en línea: `notifyOrderReceived`/`Confirmed`/`Ready`/
`OutForDelivery`/`Cancelled` → plantillas `pedido_recibido` / `pedido_confirmado`
/ `pedido_listo` / `pedido_en_camino` / `pedido_cancelado` (nombres exactos,
idioma código **`es`** NO `es_MX`). Se disparan desde `online-orders.ts` (webhook
de Stripe, accept/reject) y `orders.ts` (marcar listo/en camino). Guía completa
de plantillas y variables: `docs/WHATSAPP_SETUP.md`.

Credenciales (env): `META_WA_PHONE_ID`, `META_WA_TOKEN` (las MISMAS que usa
`reservations.ts` para la confirmación de reserva — cambiarlas afecta ambos flujos;
el nombre de esa plantilla sale de `META_WA_TEMPLATE`, ver
`docs/WHATSAPP_SETUP.md` → `reserva_confirmada_bruma`),
`META_WA_VERIFY_TOKEN` (handshake del webhook). Si falta phone id o token,
`sendTemplate` hace **no-op silencioso**; el error de Meta queda en logs
(`❌ WhatsApp error (...)`). El envío es un POST nuestro hacia Meta — el webhook
NO interviene ahí.

**Gotcha — la plantilla en Meta y el código deben coincidir EXACTO** (nombre,
idioma `es` vs `es_MX`, número de variables, y si hay encabezado o botón de URL
dinámica, su parámetro). Cualquier diferencia = Meta rechaza el mensaje completo
y solo queda un `❌ WhatsApp error` en los logs (que se pierden al reiniciar el
contenedor). Ya pasó: `pedido_confirmado` existe en `es_MX` y `pedido_listo` en
`en`, el código mandaba `es` → ningún cliente recibía "confirmado" ni "listo"
(ahora el idioma por plantilla vive en `TEMPLATE_LANGUAGE` de `lib/whatsapp.ts`).
**Hay DOS cuentas de WhatsApp Business:** la real **BRUMA `1269476078393489`**
(número Cocina BRUMA +52 56 5682 0746, el de `META_WA_PHONE_ID`) y una de
prueba de Meta (`3167787440097024`, "Test WhatsApp Business Account") con copias
viejas de las plantillas, que es a la que apunta `META_WA_BUSINESS_ACCOUNT_ID` —
no la uses para diagnosticar. Para ver qué tiene Meta de verdad:
`GET /v19.0/1269476078393489/message_templates?fields=name,status,language,components`
con `META_WA_TOKEN` (correrlo dentro del contenedor del api-server). En el
servidor el `.env` que usa Docker es `~/bruma-manager/.env` (raíz), no el de
`api-server/`.

**Auto-respuesta "este chat es solo para avisos":** `handleInboundWhatsApp` en
`whatsapp.ts`, llamado desde `routes/whatsapp.ts` por cada mensaje ENTRANTE real
del cliente. Manda texto libre (permitido dentro de la ventana de 24h que abre
el cliente al escribir — no necesita plantilla), con rate-limit de 6h por número
(Map en memoria, se pierde al reiniciar). Texto configurable con
`WHATSAPP_AUTO_REPLY` (acepta `\n` literal → salto de línea real). **Requiere
suscribir el webhook al campo `messages` en Meta** (Meta → app → WhatsApp →
Configuración → Webhook fields).

**Gotcha — el id del servidor se reparte UNA sola vez por línea del carrito:**
en `handleSendToKitchen` (rama de orden EXISTENTE), el emparejado de
`cart[i].itemId` contra los items que devuelve el API filtra por `productId`
**y descarta los ids ya reclamados** (`claimedItemIds`), prefiriendo el que
coincide también en `productName` (ahí viaja la variante). Emparejar solo por
`productId` dejaba a dos líneas del MISMO producto —Americano Frío y Americano
Caliente, p. ej.— con el mismo `itemId`: anular, marcar entregado o cambiar
cantidad apuntaban al item equivocado, y aguas abajo
`restorePackageLinksAfterReload` armaba un `Dictionary(uniqueKeysWithValues:)`
con claves duplicadas y **tumbaba la app a media comanda** (crash reports del 3
y 4 de octubre, `EXC_BREAKPOINT` en `_NativeDictionary.merge(trappingOnDuplicates:)`).
Regla general: en este ViewModel nunca uses `Dictionary(uniqueKeysWithValues:)`
sobre datos que vienen de red o del carrito — usa `uniquingKeysWith:`.

## Backend: la API no tiene auth (todavía)

`middleware/auth.ts` deja pasar todo y `api.cocinabruma.com.mx` es pública. Mientras
no haya token por dispositivo: **toda respuesta con filas de `user_profiles` pasa por
`publicEmployee()`** (`lib/publicEmployee.ts`, quita `pinHash`/`passwordHash`). Un hash
de PIN de 4 dígitos se rompe en minutos; antes `GET /api/employees` y un
`/employees/debug` los regresaban a cualquiera. `verify-pin` corta con 429 tras 15
fallos en 10 min por IP (en memoria) y nunca escribe el PIN en logs.

## Backend: rooms de socket

`api-server/src/sockets/events.ts` centraliza los `emit`. Rooms activos:
`room:pos`, `room:tables`, `room:dispatch`, `room:waitress`,
`room:customer_display`. Un cliente conectado a `room:pos` recibe updates de
cualquier cambio, sin importar qué cliente lo originó (POS, Mobile o el panel
web) — el broadcast es del backend, no punto-a-punto.

**Quirk conocido:** `GET /api/tables` (listado) siempre regresa
`itemCount: 0` — solo `GET /tables/:id` (detalle de una mesa) calcula el
`itemCount` real. Si algo necesita contar items por mesa desde el listado,
hay que pedir el detalle o ajustar el endpoint, no asumir que el campo del
listado es confiable.

**Orden cancelada = `paymentStatus` sigue en `"pending"` para siempre.** "Orden
activa de una mesa" es pago pendiente **y** `status <> 'cancelled'`
(`routes/tables.ts`, lista y detalle). Sin el segundo filtro, cada mesa libre traía
una orden cancelada como `activeOrder` y el iPad no dejaba unir mesas ("No puedes
unir 2 mesas con orden activa"). Cualquier consulta nueva de "cuentas abiertas" debe
excluir canceladas.

**Handlers de `order:updated`/`rush`/`hold` en POSViewModel: aplicar el
payload, no refetch en bloque.** Con 2+ iPads suscritos a `room:pos`/
`room:tables`, cualquier acción en cualquiera de los dos dispara el evento en
AMBOS dispositivos — un handler que hace refetch de red en cada evento se
multiplica encima de los polls de respaldo (60s tablas, 25s pendientes
online). `setupSocketCallbacks` en `POSViewModel.swift` ahora aplica el
payload que ya llega (`applyOrderUpdatedPayload`, decodificando el dict a
`Order` con `JSONDecoder` + `.convertFromSnakeCase`, igual que `APIService`)
directo a `cart`/`tablesWithReadyItems`/`deliveryOrders` en vez de llamar
`refreshOrderFromSocket()`/`refreshReadyItemsAndDelivery()` sin condición; el
único refetch que queda es cuando el payload de plano no trae `items` (p.ej.
endpoints que solo regresan la fila cruda de `orders`) y es sobre la mesa
abierta, no global. `order:rush`/`order:hold` ya traen `priority`/`onHold`
completos, así que `updateDeliveryOrderFlags` los aplica con
`Order.withPriorityAndHold(...)` (copy con esos 2 campos reemplazados) sin
tocar red. Si se agrega un nuevo handler de socket, el default debe ser
"aplicar el payload", no "refetch y ya".

**Gotcha — el eco de nuestro propio envío duplicaba platillos (ticket y cobro
mal):** `POST /orders/:id/items` emite `order:updated` con la orden completa, y
ese eco le llega al MISMO iPad mientras `handleSendToKitchen` todavía espera la
respuesta. `applyDecodedOrderToCart` metía la copia del servidor de los items
nuevos sin quitar la copia local (aún sin `orderId`) → carrito duplicado, y
como `payOrder` manda `subtotal` calculado del carrito, el cobro quedaba inflado;
el siguiente refresh lo "arreglaba" solo. Por eso `isSyncingCartToServer` hace
que los ecos de la mesa abierta se ignoren mientras este dispositivo manda items
(`handleSendToKitchen` y `handleCheckout`). Si agregas otro flujo que llame
`addItemsToOrder`/`createOrder`, préndelo también y empareja ids con
`claimServerItems`.

**Tarjetas de "Órdenes" (para llevar/delivery) = orden fijo por `orderNumber`.**
`GET /api/orders` no ordena y `separateDeliveryOrders` agrupaba en un `Dictionary`
y lo recorría: el orden cambiaba en cada refresh/evento de socket y las tarjetas
brincaban justo al tocarlas. Ahora ordena por `(orderNumber, id)` y agrupa
conservando la primera aparición. Cualquier lista que el mesero toque: nunca
salgas de un `Dictionary` sin ordenar.

**Chips del mapa de mesas (`TableMapView.swift`) NUNCA deben tomar el `vm`
completo.** `TableMapChip`/`MergedTableChip` reciben solo el `Table` (o los
`members: [Table]` ya resueltos por el padre) + primitivos (`Bool`s) +
callbacks — nunca `@ObservedObject var vm: POSViewModel`. Con `vm` completo,
cualquiera de sus ~150 `@Published` fuerza un re-render de CADA chip del
mapa (no solo el que cambió), en un mapa con 20-50+ mesas eso es jank real en
cada evento de socket. `TableCardView` en `TableSelectionView.swift` (la
vista de lista/grid, no el mapa) ya seguía este patrón — es la referencia a
copiar para cualquier chip/celda nueva del mapa.

## Menú Admin del carrito (Bruma POS iPad)

`AdminMenuDialog` solo elige la acción; eliminar, invitar, reemplazar y
modificador se hacen **sobre el carrito real** (`Views/CartAdminMode.swift`,
estado `cartAdminAction` y compañía en `POSViewModel`). El PIN de admin/manager
se pide al final, no al entrar.

**Reemplazar usa el menú normal con su flujo:** con un renglón elegido
(`replacementTargetId`), los dos `addToCart` llaman a `captureReplacement`, que
desvía lo que armó el flujo (variante, selecciones, paquete) a
`pendingReplacementItems` y abre el PIN en vez de agregarlo. Si agregas otra
forma de meter platillos al carrito, que pase por `addToCart` o el reemplazo
se la salta. Un item ya guardado se cambia con
`POST /api/orders/:id/items/:itemId/replace` (anula el viejo o solo N unidades
e inserta los nuevos en un batch); **no imprime comanda a propósito** — no
reusar `POST /orders/:id/items`, que sí imprime. Un paquete se cambia completo.
Lo nuevo hereda asiento, tiempo, entregado e invitado del viejo. Sin enviar a
cocina no pide PIN (eliminar/reemplazar); invitar y modificador siempre.

**Cambiar un incluido = el flujo del paquete abierto en SU paso, no el menú.**
`startPackageChildReplacement` busca el paso que lo generó (la selección del
padre si el carrito la trae; si vino del servidor, que no trae selecciones, el
nodo con una opción `emitsChildItem` del mismo `refProductId`) y fija ahí el
flujo (`packageChildReplacement`): sin "Atrás", sin "Sin …", una sola opción
aunque el paso sea múltiple, y no se puede cambiar de categoría. Se recorren
solo los nodos con `childOwnerOptionId` = opción elegida (variante/subflujo del
hijo) y `FlowEngine.buildItems` arma el hijo desde ese camino parcial — el
motor no se tocó. El hijo queda a $0 colgado del mismo padre; la diferencia de
`priceDelta` (opción vieja + su subflujo vs. nueva) se suma al PADRE, y la fila
de `order_item_selections` del padre se re-apunta al hijo nuevo
(`hostSelection` en el endpoint; `applyLocalHostSelection` si no se ha enviado).

**Orden del carrito y del ticket = orden en que se agregó.** `order_items`
de un mismo envío compartían `created_at` (now() = inicio de la transacción)
y `GET /orders` no ordena, así que el carrito "brincaba" en cada
`order:updated`. Ahora `prepareOrderItemWrites` escalona `created_at` 1 ms
por renglón, un reemplazo hereda el del original, y el POS SIEMPRE arma el
carrito con `POSViewModel.cartOrdered` (por `createdAt`, cada hijo bajo su
padre); `applyDecodedOrderToCart` reinserta en el mismo lugar, no al final. Si
agregas otro lugar que construya el carrito desde `order.items`, pásalo por
`cartOrdered`. El ticket de cuenta y el pre-ticket salen de `ticketLines(for:)`
en ese orden (antes era un diccionario por asiento: orden al azar, hijos antes
que padres), mandados en una sola lista.

**Impresora: solo caracteres U+0000–U+00FF.** El print-server selecciona
WPC1252 y escribe `'binary'` (un byte por carácter JS): un símbolo fuera de
Latin-1 se trunca (`↳` U+21B3 → 0xB3 → "³"). En los recibos el incluido va con
`»` y los modificadores con `·`; no uses flechas/box-drawing Unicode.

**Ticket de cuenta = tabla Producto | Cant | Precio** (`receiptItemsBlock` en
`print-server/server.js`, usado por `/print` y `/print-seat-bill`). Un incluido
de paquete se imprime SIN precio: el POS manda su `total` como
`0 - modificadores` (una bebida con extra de $5 llegaba como `-$5` justo encima
de `+$5`), y su valor ya va en el padre. Los totales de `/print` usan
`totalRow` para caer en la misma columna de Precio; si agregas un renglón de
totales, úsalo en vez de calcular espacios a mano. `waiterName`/`guestCount`
son opcionales en el body (el POS los manda desde `handlePrint`).
**La impresora de tickets ignora `ESC J n`** (avanzar n puntos): se probó en
papel y los platillos salían pegados. Los huecos verticales van con
`vgap(dots)` (`ESC 3 n` + salto vacío + regreso a `LINE_BODY`), y las
divisiones con `hairLine()` (1 punto), no con `solidLine` gruesa.

**Ticket de corte** (`buildCorteTicket` en `print-server/server.js`): "Ventas
netas" y "Total con propinas" usan las MISMAS fórmulas que `CorteViewModel`
(`totalNetSales`/`totalNetTips`, el número grande de la vista de Caja) — si
cambias una, cambia la otra. `register`/`printedBy`/`movements.*.items` son
opcionales (iPads con build viejo no los mandan).

**Resumen del turno** (`buildSummaryTicket`, `/print-summary`): el cliente
manda cada renglón (`items: [{productId, name, qty, category, categorySort,
kind}]`, `kind` = `sold`/`package`/`guest`, SIN anulados) y el print-server
agrupa categoría → producto → variante (separa la variante por el último
`" - "`). La regla de qué cuenta vive dos veces: `CashRegisterViewModel.summaryItems`
(iPad) y `handlePrintSummary` en `app/(dashboard)/cash-register/page.tsx`.
El payload viejo (`products` ya sumado) sigue funcionando como una sola categoría.
El agrupado del ticket (`groupSummaryItems`: categoría → producto → variante,
"Otros" al final, un solo nombre = se muestra completo) tiene **dos espejos a
mano**: `ResumenView.swift` (iPad) y `cash-register/_components/resumen-view.tsx`
(dashboard). Si cambias la regla en uno, cámbiala en los tres.

Pruebas sin tocar la caja, desde `print-server/`: `npm run test:corte [url]`
y `npm run test:resumen [url]` (`scripts/test-print.js` → `POST
/print-corte/test` / `/print-summary/test` con datos dummy).

## Caja: el corte se calcula EN VIVO desde `orders`

`GET /api/cash-register/:id/corte` (y `/report`) recalculan ventas por método,
propinas por método, efectivo esperado y comisiones **en cada llamada**, leyendo
`orders` (where `cashRegisterId` + `paymentStatus='paid'`) y `order_payments`
para splits. Las columnas `cash_registers.cash_sales`/`terminal_sales`/etc. se
escriben al cerrar pero **nunca se leen**; `sales_history` está definida en el
schema pero **no se usa** (legacy del backend Next viejo). Consecuencia: para
corregir una venta basta con actualizar la fila de `orders` — todo lo que
depende se recalcula solo, en caja abierta o cerrada.

`POST /api/orders/:id/payment-details` hace justo eso: corrige `paymentMethod`,
`tip`, `tipPaymentMethod`, recalcula `total = subtotal + tip`, sincroniza la
transacción `type:'sale'` ligada y deja audit log. No aplica a órdenes con pago
dividido (`order_payments`), web/online ni plataforma. Emite `order:updated` +
`order:paid`. (`POST /api/orders/:id/tip` es el hermano viejo, solo propina —
sigue existiendo.)

**Caja del dashboard = la del iPad** (`app/(dashboard)/cash-register`, piezas
en `_components/`): mismo selector Caja · Corte · Resumen, mismo acomodo, mismos
colores de método (`METHOD_COLORS` = tonos de PaymentView) y TODOS los números
salen de `GET /api/cash-register/:id/corte` (espejo Next del corte del
api-server; comparados campo por campo: solo difiere `commissions.rate`, que no
se muestra). No vuelvas a calcular ventas/esperado en la página: la versión
anterior sumaba `total` con propina y tomaba depósitos de columnas que nadie
recalcula. Imprimir corte manda el MISMO body que `CorteViewModel.printCorte()`
(`buildCortePrintBody`). El cierre web (`close-register-dialog.tsx`) usa
`POST /api/cash-register/:id/close`, que NO exige supervisor: solo guarda el
motivo en auditoría; arriba de la tolerancia ($10) la UI exige el motivo.
Historial de cortes: la lista (`GET /api/cash-register?status=closed`) también
recalcula en vivo ventas/esperado/diferencia con `registerTotals`
(`lib/cash-register/register-totals.ts`, espejo `api-server/src/lib/registerTotals.ts`),
igual que los dos cierres de caja. Antes guardaba una fórmula vieja (efectivo con
propinas de tarjeta, sin splits) y marcaba faltante en cortes que sí cuadraban;
las columnas de cajas cerradas antes del fix siguen mal: no las leas. El detalle
es el mismo `CorteView` recalculado en vivo.

**Corte y Resumen en el POS = secciones de la tab de Caja, no sheets:**
selector `Caja · Corte · Resumen` en el header de `CashRegisterView`
(`@State section`). `CorteView` NO tiene ViewModel propio: recibe el mismo
`corteVM` que pinta la tarjeta de Ventas Netas (tocarla lleva al Corte), así
que pantalla, tarjeta y ticket nunca difieren; se refresca al entrar.
`printCorte` regresa `Bool` para el toast.
El botón "Cerrar caja" vive en el pie del Corte (solo con la caja abierta); el
"Cerrar" del grid de la vista Caja NO abre el cierre, lleva al Corte — a
propósito, para que nadie cierre sin revisarlo.
Cerrar caja = `CloseCashRegisterView` (fullScreenCover, conteo por
denominación o total) y toma esperado/desglose del mismo `corteVM`; el conteo
se agrega a la nota de cierre ("Conteo: 12×$500, …"). Depósito, sangría,
reembolso (PIN con `PinNumpadView`) y propina son `.bottomSheet` en
`CashRegisterSheets.swift`. **Gotcha:** la Caja se re-bloquea a los 2 min sin
toques (`CashRegisterViewModel.startInactivityTimer`); cualquier pantalla que
se presente ENCIMA (cover/sheet del sistema) debe llamar
`vm.resetInactivityTimer()` en sus toques o se cierra a media operación.

UI: en el dashboard, botón "Editar pago" en el modal de historial de
`/cash-register`. En el POS, al tocar una orden en la tab de Caja se abre
`CashRegisterView.orderDetailSheet` (NO `OrdersHistoryModal.swift`, que es
**código muerto** — no se presenta en ningún lado) → botón "Editar método de
pago y propina" → `EditOrderPaymentSheet` (archivo propio, reusable).

## Dividir la cuenta en tickets

`POST /api/orders/:id/split-into-tickets` crea órdenes hermanas
(`split_group_id`) en un solo `db.batch`. **Los incluidos de un paquete no se
asignan: siguen a su platillo** (antes se quedaban en la orden original y salía
un ticket de puros $0); al partir un renglón se clonan con sus incluidos y
selecciones. Si todo quedó asignado, el POS deja el primer ticket en la orden
original en vez de vaciarla y cancelarla. El % de lealtad se copia a todos los
tickets; la tarjeta NO (cada uno sumaría su sello).

En el POS, una sola pantalla (`SplitBillViews.swift`, `paymentStep =
"split-assign"`). `itemAssignments` usa `splitKey` (id del servidor), nunca el
índice del carrito ni el id local: ambos cambian con cada `order:updated`.
`tableTickets != nil` = modo tickets: el carrito es de UN ticket, y
`refreshOrderFromSocket`/`applyOrderUpdatedPayload` pasan por
`syncTableTickets` en vez de fusionar las órdenes de la mesa (fusionarlas hacía
cobrar varios tickets en uno). Lo no enviado de cada ticket vive en
`unsentByTicket`. Mientras se cobra o en "Pago completado" no se toca el
carrito; al terminar se pasa solo al siguiente ticket.

## Promociones

El POS web (`app/bar`, `app/dispatch`, `orders/new|pay|dispatch`) se **eliminó**
(obsoleto: las ventas van por Bruma POS en iPad). Las rutas `app/api/*` que
usaba se dejaron intactas.

El creador de promociones guarda ids de variante como
`${productId}::${variantName}` en `productIds` (estable aunque se reordenen);
el formato heredado `${productId}-variant-${idx}` se convierte una vez con
`npx tsx scripts/migrate-promotion-variant-ids.ts --apply` contra la DB real
(sin `--apply` solo muestra el plan).

**Quién calcula el descuento: el POS, no el servidor.** `PromotionEngine.swift`
(compartido iPad/Mobile) decide qué pieza sale gratis y manda
`promotionId/promotionName/originalPrice/promotionDiscount` por renglón; el
api-server solo lo guarda. Cambiar una regla de promo = recompilar las apps.
Espejo TS en `lib/promotions/engine.ts` (lo usa el simulador "Pruébala" del
editor del dashboard); los dos se fijan con
`lib/promotions/fixtures/engine-vectors.json` (TS: `npx tsx
lib/promotions/__tests__/engine.test.ts`; Swift: primera línea de
`Bruma POS/PromotionEngineVectorVerification.swift`). Reglas: cada PIEZA cuenta
una vez, combos antes que 2x1/%/$, toda la orden (no por asiento), lo gratis es
lo más barato; incluidos de paquete e invitados no participan.
**`combo_rules` tiene dos formatos:** v2 = objeto `{version:2, groups, reward,
repeat}` (premio por grupo "refresco gratis" o al combo: %/$/precio especial;
`promotions.discount_*` va en null) y legacy = arreglo de reglas con el
descuento en `discountPercentage` (% al combo) o `discountAmount` (¡$ a CADA
platillo!, el bug original — se conserva tal cual para filas viejas; el editor
las pasa a v2 al guardar). Un build viejo del POS no decodifica v2 y no aplica
el combo (falla seguro, nunca cobra de menos).
**`unitPrice` puede venir ya rebajado** (cuando todas las piezas del renglón
llevan el mismo descuento) o no (descuento parcial): el neto del renglón es
siempre `CartItem.netTotal` = `(originalPrice ?? unitPrice) * qty −
promotionDiscount`. Restar `promotionDiscount` a `unitPrice * qty` lo descontaba
dos veces (pasaba en la tarjeta de promo del carrito).
**Crear/editar promos = solo dashboard** (`/promotions` → `/promotions/[id]`,
validación en `lib/promotions/input.ts`). Las apps solo pausan/eliminan; el
`PATCH /api/promotions/:id` del api-server acepta únicamente `active` (antes
pasaba el body crudo y el editor del iPad guardaba `{id1,id2}` en vez de JSON).

**Tiempo real de promociones:** el CRUD del dashboard vive en rutas Next.js y
Socket.IO vive en el proceso `api-server`, por lo que las rutas Next notifican
`POST /internal/promotions/notify` y esperan a que termine antes de responder
(sin propagar el error). No convertirlo en fire-and-forget: un runtime
serverless puede terminar la invocación antes de despachar ese fetch.
`API_SERVER_URL` debe estar configurada en el deployment del dashboard para
apuntar al api-server; una falla de esa notificación nunca revierte una
escritura ya confirmada.

## Pedidos en línea: que nunca quede uno "en el aire"

Un pedido web con pago confirmado (`paymentStatus` `authorized`/`paid`) y
`status='pending'` = esperando que el POS lo acepte o rechace en la pantalla
verde. Antes, si el POS se perdía el evento de socket `order:online` (reconexión,
app en background), el pedido quedaba pendiente sin forma de atenderlo. Ahora
hay 4 capas, todas independientes:

1. **Socket** `order:online` → pantalla verde + sonido en loop (como siempre).
   `emitOnlineOrder` se RE-emite cada 60s para los que llevan >90s sin atender
   (`remindPendingOnlineOrders` en `online-orders.ts`, corre desde `index.ts`).
2. **Poll de reconciliación** (POS): `POSViewModel.reconcilePendingOnlineOrders`
   consulta `GET /api/orders/pending-online` cada 25s, al reconectar el socket
   (`SocketService.onReconnect`), al volver del background (`scenePhase`), y al
   tocar la notificación local. Si hay uno y no se está mostrando → lo trae a
   la pantalla verde. Garantiza que aparezca sin importar dónde esté el POS.
3. **Notificación LOCAL** (no push del server — decisión explícita): la agenda
   el propio POS (`LocalNotificationManager`) al detectar el pendiente: una
   inmediata + una que se repite cada 2 min hasta atenderlo. `AppDelegate`
   (vía `@UIApplicationDelegateAdaptor`) solo existe para mostrarlas en
   foreground y manejar el tap. No requiere capability ni entitlement.
4. **Fallback manual**: si el pedido `pending` se abre en el cart (desde la
   lista de delivery), el botón grande deja de ser "Marcar listo" y muestra
   **Confirmar / Rechazar** apilados (`confirmOnlineOrderFromCart` /
   `rejectOnlineOrderFromCart`).

**Un pedido en línea se "aparta" entre dispositivos (sockets, en memoria).**
Cuando un POS entra a aceptar/rechazar emite `online_order:claim`; el servidor
(`sockets/events.ts`, `onlineOrderClaims`) avisa `online_order:claimed` a los
demás, que dejan de sonar y quitan la pantalla verde. Se libera
(`online_order:released` → todos vuelven a sonar) si quien lo tenía lo suelta
(vencen sus 2 min de revisión), **se desconecta** o pasan 150s. Al aceptar o
rechazar sale `online_order:resolved` y todos cierran. Gana el primero que lo
pide; a quien se conecta tarde se le reenvían los apartados al entrar a
`room:pos`. El recordatorio de 60s se salta los pedidos apartados. La identidad
es `SocketService.deviceId` (no el id del socket, que cambia al reconectar).
Si agregas otra forma de resolver un pedido en línea, llama
`emitOnlineOrderResolved`; el poll de 25s es solo la red de seguridad.

## Flujos v2: grafo con ramas, paquetes padre/hijo

Reemplazó el motor lineal (`steps[]` + `currentStepIndex++`) por un **grafo
real**: nodos + aristas con condiciones. Contrato completo en
`docs/FLOWS_V2_PLAN.md`; cómo probar en `docs/FLOWS_V2_COMO_PROBAR.md`;
pendiente de la web pública en `docs/FLOWS_FASE2_WEB_PUBLICA.md`.

Tablas: `flow_definitions` / `flow_targets` / `flow_nodes` /
`flow_node_options` / `flow_option_price_overrides` / `flow_edges`, más
`order_item_selections` y las columnas `order_items.parent_item_id`,
`order_items.package_label`, `products.flow_tags`.
`modifier_steps` / `modifier_options` / `product_flows` quedan **legacy
solo-lectura** (se borran en la fase final).

**Gotcha de impresión — compuerta de paquete:** la decisión "¿Paquete? →
Sin paquete" no es una instrucción de cocina: antes se imprimía como
`-> Sin Paquete` debajo del platillo y solo ensucia la comanda. Una selección
es una compuerta
cuando ocurre en un nodo de entrada (`flow_nodes.is_entry = true`) de un flujo
que tiene, en **cualquiera de sus nodos**, al menos una opción
`emits_child_item = true`, y esa selección no generó hijo (`child_item_id` /
`childItemIndex` nulo). No se imprime ni se espejea como modificador: el filtro autoritativo está en
`api-server/src/lib/kitchenPrint.ts`; `print-server/server.js` mantiene el
resguardo legacy para snapshots, y POS Swift aplica la
misma regla sobre el grafo ya resuelto.

**Evaluación: el servidor resuelve, el cliente camina.** El resolver compone el
grafo completo (selección por targets, splice de varios flujos, expansión de
categorías a productos, `effectivePrice`, `isBeverage`, `variantChoices`) y lo
manda de un jalón. El cliente no hace **ninguna** petición entre nodo y nodo —
eso es requisito de UX, no detalle.

**Un nodo sin opciones es un NODO DE PASO**: invisible para el mesero, el motor
lo atraviesa evaluando sus aristas. Es lo que permite ramificar según
producto/variante antes de preguntar nada (así el paso "Tipo de leche" solo
aplica a `variantNameIn:["Caliente"]` + `productHasTag:"con-leche"`).

**`childIndex` vs `childItemIndex` — la frontera donde ya se rompió una vez:**
el motor (TS y Swift) expone `childItemIndex`, que es el índice dentro del array
de **hijos**. El cable usa `childIndex`, que es el índice dentro del array
`items` **completo** del body, y el backend valida
`records[childIndex].parentIndex === record.index`. La traducción va **en la capa
adaptadora** (`POSViewModel.itemDicts(for:)`), nunca dentro del motor: cambiarla ahí hace divergir las dos
implementaciones y rompe los vectores compartidos. Mandar el nombre equivocado
no da error — `child_item_id` queda en `null` en silencio.

**Ramas = todo se compila en el servidor a lo que el motor YA entiende.** El
motor del cliente (TS y Swift) no tiene pila ni sabe de variantes excluidas,
subflujos propios o hosts multi, y no se tocó: el composer los traduce a nodos
de paso + condiciones `variantNameIn` / `optionSelected`, así las apps ya
instaladas lo reciben sin actualizar. Si agregas una capacidad de ramas, el
default es compilarla igual, no extender el motor. Piezas:
- **Variante excluida de un flujo** (`flow_targets.variant_name`, solo en un
  `exclude` de producto; "Paquete en Orden de 3, no en Pieza"): nodo
  `<flowId>:variant-gate` que entra al flujo solo con `variantNameIn`. Se emite
  el nombre crudo Y el recortado: en datos reales hay `"Orden de 3 "` con
  espacio al final y el cliente compara el string tal cual.
- **Cuadritos** (`flow_node_options.hidden_refs`): lista de OCULTOS
  `"<productId>"` / `"<productId>::<variante>"`, para que un platillo nuevo de
  la categoría aparezca solo. `subflow_hidden_refs` es lo mismo para "este
  platillo no abre su subflujo".
- **Subflujo de una opción** (`child_flow_mode`): `inherit` (el flujo que le
  toque al producto hijo, lo de siempre), `none`, o `custom` + `child_flow_id`
  → un flujo con `flow_definitions.parent_flow_id`, que **nunca** aplica por
  targets. Se crean con `scope_kind='product'` y sin targets a propósito: así
  tampoco aplica en un composer que no conozca `parent_flow_id`.
- **Host multi**: una compuerta `<nodeId>:gate:<optionId>` por opción
  (`optionSelected`) encadenadas a un `<nodeId>:join` que hereda las salidas.
- **Anidado**: solo los subflujos `custom` anidan (tope 3); uno heredado nunca,
  para que el flujo de un hijo no arrastre el de un nieto.

**Subflujos de hijos:** al
resolver una opción `emitsChildItem`, el composer splicea
el flujo aplicable del producto hijo ya en el mismo grafo.
Los flujos activos del anfitrión se excluyen al resolver cada hijo: reentrar
`Paquete` por `Entrada → Pescadito` volvería a pedir un paquete dentro de sí
mismo y el traversal no tiene una pila para soportarlo. Instancias hermanas
sí pueden usar el mismo subflujo (por ejemplo, cada bebida elegible obtiene su
propio `Bebida Preparada`). Los nodos/ opciones instanciados llevan `:sub:<hostOptionId>`,
`sourceNodeId`/`sourceOptionId` para persistir los UUID reales y
`childOwnerOptionId` para enviar sus selecciones al hijo correcto. No se
anidan nietos y una referencia directa al producto anfitrión se corta. El
motor expone ese dueño como `ownerChildItemIndex`; solo el adaptador traduce al
`childIndex` del body completo.

La atribución final vive exclusivamente en `POSViewModel.buildFlowCartItems()` e
`itemDicts(for:)`: las selecciones con `ownerChildItemIndex` se guardan y se
envían en el `CartItem` hijo, sin `childIndex`; nunca se espejean en los
`customModifiers` del padre. Al persistir una instancia spliceada, el motor usa
`sourceNodeId` / `sourceOptionId` en lugar del id con `:sub:`: el backend valida
esos campos como UUID puros antes de insertar `order_item_selections`.

**Editor de flujos (`components/flow-editor/`) — las aristas no se editan.**
Izquierda: árbol de ramas de solo lectura (`buildTree`). Derecha: un paso a la
vez en 4 pantallas (Pregunta → Opciones → Precios → Qué sigue). `model.ts` es
el ÚNICO lugar que traduce "qué sigue" a aristas (`setDefaultNext`,
`setOptionNext`, `addBranchStep`); la arista default sin condición siempre va
al final porque gana la primera que cumple. `ChipGrid` es el mismo componente
en los tres lugares donde algo se expande (a qué platillos aplica, qué muestra
una categoría, quién abre subflujo). "Probar" camina el grafo que resuelve el
servidor (`?format=graph`) con el motor real: usa lo guardado, no el borrador.
Limitación conocida: una opción de CATEGORÍA no puede tener camino propio (su
id en runtime es `raw:producto:variante` y la arista apunta al id crudo); el
editor no ofrece esa rama.

**Comentarios por platillo (POS/Mobile):** `Styles/NotesTargetPicker.swift`
(compartido, en `membershipExceptions`). `tempNotes`/`selectedQuickNoteIds`
siguen siendo el borrador del platillo ACTIVO; `selectNotesTarget` guarda el
anterior en `notesDraftsByItem` y apunta `pendingCartItem` al hijo, que es lo
que las vistas ya usan para filtrar notas rápidas. No hizo falta tocar API ni
impresión: cada `order_item` ya viajaba con su `notes`.

**`CartItem.id` es `var`, no `let` — de eso depende que un paquete siga unido.**
Un `let id = UUID()` en un struct `Codable` se codifica pero NO se decodifica
(el compilador solo avisa con un warning). Al recuperar un borrador local
(`CartDraftStore`) cada platillo nacía con id nuevo y los hijos conservaban
`parentLocalId` con el id viejo: borrar el padre dejaba a los hijos en el
carrito y la primera rama conectora desaparecía. Todo lo que agrupa un paquete
en el carrito (`removeCartGroup`, `cartRenderElements`, la rama de
`CartItemRow`) compara `parentLocalId` contra `id`; si vuelve a fallar algo de
paquetes tras salir y volver a una mesa, revisa primero esa igualdad.

**Paquete en el carrito del iPad = UNA tarjeta.** `CartItemRow.packageCard`
dibuja al padre con sus incluidos adentro (pozo hundido, plegable), y
`CartView` se salta a los hijos (`isDrawnInsidePackageCard`) en vez de pintarlos
como renglones. `vm.cartRenderElements` (compartido con Mobile) sigue
devolviendo a los hijos: quien los omite es la vista, no el ViewModel. El
estado de plegado vive en `CartView.collapsedPackageIds`, no en `@State` del
renglón, porque el `LazyVStack` recicla renglones al hacer scroll.

**Tres copias a mano que hay que mantener en sync (el repo ya vivía así):**
`lib/flows/compose.ts` ↔ `api-server/src/lib/flowCompose.ts` (duplicadas porque
`api-server` es un proyecto TS aparte, `rootDir:"."`, que no puede importar de la
raíz), y los motores `lib/flows/engine.ts` ↔
`Bruma POS/Bruma POS/Services/FlowEngine.swift`. La protección NO es la
disciplina: son los **vectores compartidos**
`lib/flows/fixtures/{engine,compose}-vectors.json`, que ambos lados cargan y
corren. Si agregas una regla, agrega su vector o la divergencia vuelve a ser
silenciosa.

**Gotcha ya corregido — igualdad con nulos en el match de targets:** el
`matches(target, product)` del composer comparaba
`target.subcategoryId === product.subcategoryId` sin excluir nulos. Un target de
scope *producto* trae `subcategory_id` y `category_id` en `NULL`, así que contra
cualquier producto sin subcategoría daba `null === null` → **todo flujo aplicaba
a todo producto**. Se destapó al consolidar Café (los cafés quedaron con
`subcategory_id = NULL`): un Capuccino pedía "Proteínas: camarón/pulpo" y
"¿Paquete? +$61". Los 7 compose-vectors pasaban igual porque sus fixtures nunca
traían nulos. Un target solo matchea por el campo que **tiene seteado**.

**Gotcha ya corregido — el aplanado legacy y el `stepType` inventado:**
`GET /api/products/:id/flow` **sin** `?format=graph` sigue devolviendo el formato
viejo (`{productId, useDefaultFlow, steps[], source}`), aplanando el grafo por la
arista de menor `sortOrder` y omitiendo los nodos de paso. Es lo único que
mantiene vivas la web pública en Vercel y las apps viejas en TestFlight. Una
versión intermedia emitía `stepType:"selection"`, que **no existe**: el `switch`
de iOS lo manda a `default: EmptyView()` y el paso se renderiza **vacío y sin
error**. El valor correcto es `"custom"`, el único que se comporta bien en single
y multi en los dos consumidores.

**Un nodo sin salida termina SU flujo, no la composición.** `composeEdges`
agrega una arista implícita al siguiente flujo para todo nodo sin aristas (y en
instancias de subflujo, de regreso a las salidas del anfitrión). Antes cortaba
todo en silencio: abrir `/inventory/products/[id]/flow` crea un flujo activo con
un nodo "Inicio" vacío, y ese flujo de producto (que va primero por scope)
escondió Paquete en Aguachile BRUMA. Para diagnosticar "a X no le sale el
flujo", pide el grafo real: `GET /api/products/:id/flow?format=graph`.

**Guardar un grafo es upsert por id, nunca delete + insert.**
`order_item_selections` apunta a `flow_nodes`/`flow_node_options` con
`ON DELETE SET NULL`: borrar y reinsertar la fila con el mismo id igual dispara
el SET NULL y deja huérfano el historial (ya pasó: 80 selecciones sin
`node_id`). `replaceGraph` solo borra lo que de verdad se quitó.

**Precio de una opción = base + excepciones.** Un override solo aplica a la
categoría/subcategoría/producto que nombra; una categoría nueva en los targets
cae al `price_delta` base. "Hacer paquete" tenía base $0 con overrides de $50,
así que Pescado y Especiales salían sin precio extra. El base debe ser el
precio normal y los overrides las excepciones.

**Soft delete de productos = `deleted_at` Y `active = false`.** El endpoint de
productos del api-server **no filtra `deleted_at`** y el modelo `Product` de
Swift ni conoce esa columna, así que un producto con solo `deleted_at` **sigue
saliendo en el grid del POS**. La migración de Café lo olvidó y por un rato
hubo dos Capuccinos. Los 12 soft-deletes previos del repo ya seguían la
convención: respétala.

**Levantar `api-server` en local necesita una `STRIPE_SECRET_KEY` dummy.**
`api-server/.env` no la trae y `src/routes/online-orders.ts` construye el cliente
de Stripe **en tiempo de carga del módulo**: sin la key lanza
`Neither apiKey nor config.authenticator provided` y mata el proceso antes de
escuchar. `STRIPE_SECRET_KEY=sk_test_dummy_local_only npm run dev`.

**Items hijos de un paquete tocan más de lo que parece.** Un `order_item` a $0
colgado de `parent_item_id` rompe en silencio todo lo que asume que cada item es
independiente y cobrable. Ya está resuelto en: `applyPromotions` (ignora hijos —
ese motor **muta** `unitPrice`), `calculateSupplierTotals` (`fixed_cost` **sí**
cuenta hijos porque el insumo se consumió; `percentage` los **excluye** porque el
revenue vive en el padre), los conteos de platillos del corte y de
`dashboard/stats` (las sumas de dinero no, los **conteos** sí), el split de
cuenta (los hijos no son asignables), la cascada de anulación y el rechazo de
editar un hijo. Si agregas una query nueva sobre `order_items`, pregúntate si
debe contar hijos.

**Cantidad de un paquete = cantidad de sus incluidos (por unidad).** 2x paquete
lleva 2x entrada y 2x bebida. Se mantiene en tres lugares: el POS
(`scalePackageChildren`, llamado desde el "+"/"−" y el borrado parcial del menú
admin), `prepareOrderItemWrites` (si un hijo llega con menos cantidad que su
padre, la multiplica: red de seguridad para iPads con build viejo) y
`PATCH /order-items/:id` (al cambiar la cantidad del padre, escala a sus hijos
no anulados). Si agregas otro lugar que cambie la cantidad de un padre,
escala también a los hijos.

**El Pase marca cada componente por separado, a propósito.** Marcar el padre
**no** marca a los hijos. En `convertOrdersToBatches` el hijo hereda el batch de
su raíz de forma explícita (`rootId(for:)` sube la cadena), no por coincidencia
de los 30s de gap.

## Menú impreso (Figma)

Archivo `BRUMA`, fileKey `yA1oTyRNWjfdAjln2C79b7`
(https://www.figma.com/design/yA1oTyRNWjfdAjln2C79b7/BRUMA?node-id=6-368). Se
edita con el MCP de Figma (`use_figma`). No hay código en este repo: el menú
impreso, el POS y la web se actualizan **por separado**.

**Páginas de Figma:** `Page 1` (`0:1`) = menú original con el texto en curvas,
solo referencia, no tocar. `Menú nuevo` (`6:368`) = el bueno. `Fotos` (`7:224`)
= fotos sacadas del menú web. `Componentes` (`7:225`) = platillo, logo, íconos,
QR, anzuelo, botón, etiqueta, horario. `Design System` (`39:76`) = documentación
de la identidad (ver `DESIGN.md`). `Posts` (`43:21`) = posts y stories de IG
(1080×1350 y 1080×1920, modo Verde). `Web · Mobile` (`92:2`) = rediseño
mobile first (390 px) de la web pública: pedido en línea (menú → platillo →
carrito → checkout → seguimiento), lealtad y reservar; abajo, la misma versión en
escritorio (1440 px: carrito fijo a la derecha del menú, platillo en modal).
Reservar usa calendario mensual, no una tira de días. Fila "Landing" = la home
(móvil y escritorio): sin la sección "Journey" de la web actual (pescadores,
brasas de roble: textos no confirmados por el dueño). Patrón: hero verde con
línea y anzuelo + hoja crema con esquinas de 28 que se monta encima
(`itemSpacing` −28). Es diseño, todavía no está en el código de `bruma-nextjs`.

**Hojas** (frames carta, 816×1056 = 8.5×11" a 96 dpi; márgenes de 52; dos
columnas de 328 en x=52 y x=436):

| Hoja | Nodo | Contenido |
|---|---|---|
| 1 · Portada | `4:76` | Fondo verde, línea de pesca, pez del logo, BRUMA |
| 2 · Entradas | `5:2` | Empanadas, tostadas (incl. atún), quesadillas, Para picar (roca, carnitas de atún) |
| 3 · Fríos | `5:110` | Aguachile, De la casa (Ceviche Culichi), ceviches, cocteles |
| 4 · Plato fuerte | `5:235` | Camarones, Para el antojo (sincronizada), No es del mar (tenders, ensaladas) |
| 5 · Pescados y caldos | `10:330` | Filetes, pescaditos, caldos |
| 6 · Tacos y extras | `8:225` | Tacos, órdenes y extras |
| 7 · Paquetes | `10:371` | Hazlo paquete +$50 |
| 8 · Bebidas y postres | `8:312` | Bebidas, Prepárala, Salsas de la casa, postres, QR, redes, leyenda de precios |

**Sistema:** ver `DESIGN.md` (raíz) y la página `Design System` del archivo.
Variables: `Primitivos` (ocultos: `verde/900` `004B49`, `crema/100` `F0EEE1`,
`turquesa/500` `16BAAE`… — antes se llamaban Crema/Verde profundo/Turquesa,
mismos ids), `Color` semántico con modos **Crema**/**Verde** (usar estos:
`fondo/*`, `texto/*`, `borde/*`, `accion/*`), `Espaciado` y `Radio`. Las hojas
del menú siguen ligadas a los primitivos; `Platillo`, `Botón` y `Etiqueta` ya
usan semánticos (se invierten solos en modo Verde). Estilos de texto `Menú/*`
(impreso) y `Marca/*` (redes/web/pantallas). Títulos en **Gloock**
(sustituto gratis de Larken, de Adobe Fonts); lo demás en **Montserrat**,
incluidos los precios: en Gloock chico el "$" se lee "S". Cada renglón es una
instancia de `Platillo` (`4:44`), variantes `Precio=Único` y `Precio=Pieza y
orden` (las etiquetas se cambian, p. ej. Mediano/Grande). Se edita por
propiedades (`setProperties`), no tocando el texto interno. Fotos con radio 28.

**Gustos del dueño:** minimalista y fancy; títulos de hoja no gigantes (60 px);
las reglas de paquetes en **puro texto** (probó etiquetas y lista con líneas y
las rechazó). Las opciones del filete sí van en etiquetas redondeadas.

**Gotchas al editar con `use_figma`:**
- `createAutoLayout` nace con fondo blanco: pasar `fills: []`.
- `setBoundVariableForPaint` pierde la `opacity`: reasignarla después.
- Si cambias el tamaño de una foto con `scaleMode: 'CROP'`, recalcula
  `imageTransform` o se deforma; desfase + escala no puede pasar de 1.
- Las columnas recortan lo que se salga de 328 px: tomar captura tras cada
  cambio de texto. La hoja 5 está al límite de alto.

**Reglas de paquete (lo impreso):** precio del platillo + $50 incluye una
entrada y un refresco. Aplica en aguachiles, camarones, pescados, caldos,
especiales y tacos; no en ceviches ni cocteles. Tacos y pescaditos fritos solo
por orden, no por pieza. Entrada: pescadito o quesadilla (camarón, pulpo al
ajillo, pescado) incluidos; empanada +$20 (camarón, pulpo, mixta); tostada +$25
(camarón, pescado, pulpo, calamar). Bebida: naranjada/limonada +$5; preparado
con limón y sal +$5; preparado con chamoy y chilito en polvo +$10. Los dos
preparados cuestan lo mismo fuera de paquete (sección "Prepárala").

**Pendiente (al 4 de diciembre de 2026; borrar lo que se vaya resolviendo):**
- Ceviche Culichi (hoja 3, sección provisional "De la casa"): precio $000 y
  confirmar descripción (solo se sabe: clamato y salsas negras).
- No es del mar (hoja 4): faltan precios de Ensalada de la casa y Ensalada
  Brisa (lechuga, mango, fresa, pechuga, ajonjolí garapiñado). Hoja 6: faltan precios
  del Extra de pollo y del Extra de aderezo (miel mostaza); hoja 8: precios de las
  tres Salsas de la casa. Ninguno está dado de alta en el POS.
- Precio de la tostada de atún ($000); tampoco está dada de alta en el POS.
- Precios en $0: carnitas de atún (antes "chicharrón de atún"), filete de pescado, pescado empapelado.
- Foto del pescado empapelado: reemplazar el frame `Foto pendiente · Pescado
  empapelado` de la hoja 5.
- Confirmar textos que no dio el dueño: descripción de las carnitas de atún
  (inventada, genérica; ya dice que llevan guacamole) y del caldo de camarón pelado (venía cortada).
- Confirmar que los clamatos son dos: tradicional (limón y sal) y mineral (agua
  mineral, jugo de limón y sal).
- Impreso ≠ sistema: camarones roca $169 vs $186; taco de camarón $80/$220 y
  tortilla de harina vs $85/$218 y maíz.
- Decidir si entran los cafés: están en el sistema y no en el impreso (el
  consomé de camarón $75 ya entró en Caldos).
- Dar de alta en POS/web los platillos nuevos, quitar camarones en crema
  chipotle, renombrar "Pescaditos Pqt" a "Pescaditos con guarnición" y revisar
  que el flujo "Paquete" cobre estas reglas. No se tocó nada de eso.
