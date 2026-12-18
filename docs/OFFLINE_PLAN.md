# Plan: modo sin internet / sin luz (Bruma POS, Mobile y Pase)

Estado: **plan, sin empezar** (14 de diciembre de 2026). Revisar con el dueño antes
de programar la fase 2.

## Objetivo

Que un corte de luz o de internet **no detenga el servicio**: los meseros siguen
entrando con su PIN, agregando, quitando y modificando platillos, mandando a cocina,
cobrando y liberando mesas. Al volver el internet todo queda en la nube sin
duplicados ni pérdidas.

Dispositivos que deben seguir operando: iPad de caja, **iPads/iPhones de meseros** y
el Pase. Contexto del dueño: los cortes han sido frecuentes por problemas de luz;
una vez resuelto será raro, pero se quiere el respaldo.

## Cómo está hoy (verificado en código, 14 dic 2026)

- **PIN = siempre al servidor** (`APIService.verifyPin` → `POST /api/employees/verify-pin`).
  Sin internet nadie entra.
- **Detección de "sin internet" equivocada:** `SyncEngine` usa `NWPathMonitor`, que
  solo ve si hay Wi-Fi. Con Wi-Fi bien e internet caído dice "en línea" y cada
  acción se queda colgada hasta el timeout.
- **Cola offline incompleta** (`OfflineQueueService`): solo crear orden, enviar a
  cocina, anular, transferir y estado. No cubre agregar platillos a una cuenta
  abierta, cobrar ni cerrar. Una orden creada offline no tiene id del servidor, así
  que las acciones siguientes sobre ella no tienen a qué apuntar al sincronizar.
- **Sin internet no hay comandas:** solo el api-server imprime (`kitchenPrint.ts`),
  y el api-server lee y escribe en **Neon (nube)**.
- **Sincronización entre dispositivos = Socket.IO del api-server.** Sin él, cada
  dispositivo queda aislado.
- Catálogo (`products`, `categories`) sí se guarda local (`OfflineDataStore`); lo
  demás (mesas, flujos, empleados, cuentas abiertas) no.
- **Seguridad:** `routes/auth.ts` escribe el PIN en texto plano en los logs
  (`🔐 [verify-pin] Received PIN: …`).

**Hecho clave:** el servidor de producción (`ssh bruma`: contenedores api-server,
nextjs y print-server) **está en el restaurante**: el print-server vive ahí y
alcanza a las impresoras de la red local (`192.168.0.151` / `.107`), y su dirección
es `192.168.0.152`. Lo único que está en la nube es la **base de datos (Neon)** y
lo externo (Stripe, WhatsApp, Wallet, Mercado Pago, CDN R2, web pública en Vercel).
*Confirmar en la fase 0.*

## Idea central

1. **No-break** para que la red del restaurante, el servidor y las impresoras sigan
   vivos sin luz.
2. **La base de datos principal pasa al servidor del restaurante** (Postgres local)
   y **Neon se vuelve una copia** que se actualiza sola (replicación lógica). Sin
   internet, todo sigue funcionando por la red local exactamente como hoy; cuando
   vuelve, Neon se pone al día solo.
3. **Los dispositivos encuentran el servidor por la red local** cuando el dominio
   público no responde.
4. **Modo isla en el iPad** como último recurso (sin red de ningún tipo): nunca te
   deja afuera y avisa claro qué no funciona.

Por qué así y no "cada iPad guarda su cola y la sube después": con varios meseros,
colas por dispositivo = dos versiones de la misma mesa y conflictos al sincronizar,
más una segunda implementación de toda la lógica en Swift. Con la base en el
restaurante, **la lógica sigue en un solo lugar (el api-server)**, todos los
dispositivos ven lo mismo, el Pase funciona y las comandas se imprimen normal.

## Fase 0: no-break y confirmaciones (sin código)

**Qué conectar al no-break:** módem del proveedor, router/access points, switch,
servidor `bruma`, impresora de cocina (`192.168.0.107`), impresora de tickets
(`192.168.0.151`). Los iPads tienen batería; dejar un cargador conectado al no-break
para la caja.

**Tamaño (estimado, confirmar con los equipos reales):**

| Equipo | Consumo aprox. |
|---|---|
| Módem + router + switch/AP | 20–30 W |
| Servidor (mini PC) | 30–65 W |
| 2 impresoras térmicas | 10 W en espera, picos de 60–80 W al imprimir |
| **Total** | **~100–180 W** |

- Recomendado: **1500 VA / ~900 W, línea interactiva, onda senoidal pura**, con puerto
  USB. Con ~150 W de carga da del orden de **45–90 min**. Para más tiempo, modelo con
  baterías externas o uno de mayor capacidad.
- Conectar el **USB del no-break al servidor** (NUT) para que se apague ordenado si
  la batería se va a acabar, en vez de cortarse en seco y arriesgar la base de datos.

**Confirmar en el servidor (solo lectura):**
- Que `bruma` es `192.168.0.152` y está en el restaurante.
- Cómo llega `api.cocinabruma.com.mx` a él (túnel, DNS, puertos).
- Disco y RAM libres (Postgres local cabe de sobra; la base actual es chica).
- Si el modem del proveedor sigue dando internet con luz caída (depende de que el
  proveedor tenga energía en su lado; si no, no hay internet pero sí red local).

## Fase 1: nunca quedarse afuera (iPad y Mobile) — rápida, se hace ya

No depende del no-break.

1. **Detección real de conexión:** reemplazar el "hay Wi-Fi" por un latido a
   `GET /api/health` cada ~10 s con timeout de 3 s. Tres estados:
   `enLinea` (nube), `local` (servidor del restaurante, fase 2) y `isla` (nada).
2. **Timeouts cortos** en `APIService` (≈8 s en acciones, ≈4 s en lecturas) para que
   nada congele la pantalla.
3. **PIN offline:**
   - El api-server agrega `GET /api/employees/offline-credentials` (con auth de
     dispositivo) que da por empleado: id, nombre, rol y un **verificador**
     (PBKDF2-SHA256 del PIN con sal por empleado y 100k iteraciones, calculado al
     crear/cambiar el PIN; nueva columna `pin_offline_hash`). No se expone el
     bcrypt.
   - El iPad lo guarda en el **Keychain** y lo refresca al iniciar sesión y cada hora.
   - Sin conexión, `handlePinSubmit` verifica local con CryptoKit/CommonCrypto.
   - Vence a los 7 días sin conectarse (empleado dado de baja deja de entrar).
4. **Caché local de lo necesario para operar:** mesas y layout, flujos
   (`/products/:id/flow?format=graph`), notas rápidas, descuentos, promociones,
   extras, empleados. Al iniciar, pintar desde caché y luego refrescar.
5. **Banner de estado** visible en todas las pantallas: "Sin internet · trabajando
   con el servidor del restaurante" / "Sin red · cocina NO recibe comandas".
6. **Quitar el PIN de los logs** (`routes/auth.ts`).

Resultado: con internet caído **todavía no** se puede mandar a cocina (eso es la
fase 2), pero nadie se queda afuera y el borrador del carrito (`CartDraftStore`) no
se pierde.

## Fase 2: base de datos en el restaurante (el cambio grande)

1. **Postgres en el servidor** (contenedor nuevo en el `docker-compose`, volumen
   persistente, misma versión mayor que Neon).
2. **Migración:** copia completa de Neon → Postgres local (`pg_dump`/`pg_restore`)
   en una ventana con el restaurante cerrado.
3. **Neon como copia:** replicación lógica Postgres local → Neon (publicación en
   local, suscripción en Neon; verificar que el plan de Neon lo soporta como
   suscriptor). Con internet caído, los cambios se acumulan y se mandan solos al
   volver. Alerta si el retraso pasa de X min.
4. **Apuntar api-server y nextjs** a la base local (`DATABASE_URL`). Cambiar el
   driver: hoy es `@neondatabase/serverless` (HTTP) → `pg`/`postgres-js` (TCP) en
   `api-server/src/db.ts` y `lib/db`. Revisar `db.batch` (específico de neon-http)
   y cambiarlo por transacciones.
5. **Respaldos locales:** `pg_dump` nocturno a disco + copia a R2, además de Neon.
6. **Dispositivos encuentran el servidor local:**
   - `Environment.swift`: `apiBaseURL` público + `localBaseURL`
     (`http://192.168.0.152:4000`). El latido de la fase 1 decide cuál usar.
     Socket.IO se reconecta al que esté vivo.
   - Exponer el puerto del api-server en la red local (hoy puede estar solo detrás
     del túnel).
   - Mismo cambio en Mobile (compartido) y en el Pase (`BRUMA_Dispatch`, tiene su
     propia config).
   - Fijar la IP del servidor en el router (reserva DHCP).
7. **Imágenes del catálogo:** vienen del CDN (R2). Sin internet ya cargadas siguen en
   caché; agregar caché en disco para que no salgan en blanco.

**Qué deja de funcionar sin internet (aunque haya no-break), y está bien:**
pedidos web (Stripe reintenta su webhook hasta 3 días, así que al volver entran),
WhatsApp, actualizaciones de Wallet, cobro integrado de Mercado Pago, dashboard
desde fuera del restaurante (dentro sí, por IP local).

**Riesgo principal:** el servidor del restaurante pasa a ser la fuente de verdad.
Si se muere el disco, se pierde lo no replicado. Mitigación: replicación continua a
Neon + respaldo nocturno + monitoreo del disco. Plan de recuperación documentado:
"promover Neon a principal y apuntar el servidor ahí".

**Desarrollo local:** `dev-local.sh` hoy usa el branch `dev-local` de Neon; con el
driver nuevo puede seguir así (Neon también habla TCP) o usar un Postgres local.

## Fase 3: cobrar y liberar mesas sin internet

Con la fase 2 casi todo ya funciona solo (es la misma app contra la base local).
Pendientes específicos:

- **Efectivo:** sin cambios.
- **Tarjeta:** la terminal de Mercado Pago tiene SIM propia y puede cobrar sin el
  Wi-Fi del restaurante; se captura "Terminal" a mano en el POS, como hoy. El cobro
  integrado (`docs/TERMINAL_MP_PLAN.md`) debe ofrecer automáticamente "capturar
  manual" cuando el estado sea `local`.
- **Caja:** abrir/cerrar caja y corte funcionan contra la base local. Revisar que
  nada del corte dependa de un servicio externo.
- **Lealtad:** sellar la tarjeta funciona (base local); el push a Wallet se manda al
  volver el internet (cola en el api-server).

## Fase 4: modo isla (sin red de ningún tipo)

Para cuando no hay no-break o se acabó la batería: los dispositivos no se ven entre
sí y no hay impresoras. Objetivo honesto: **no perder lo que se hace**, no fingir que
todo funciona.

- Entrar con PIN offline (fase 1) y ver las cuentas abiertas tal como estaban.
- Seguir agregando y quitando platillos **en el borrador local** de cada mesa,
  marcado "sin enviar".
- Botón **"Ver comanda"** en pantalla grande para llevarla a cocina a mano o
  dictarla.
- Al volver la red, el mesero revisa y manda cada borrador (no se manda solo, para
  evitar duplicados y conflictos entre dispositivos).
- Cobrar en isla: solo registrar "pagado en efectivo/terminal" con monto, en una
  bitácora local que el gerente revisa y aplica al volver. No libera la mesa en el
  servidor hasta aplicarse.

## Pruebas (antes de usarlo en servicio)

1. **Internet caído:** desconectar el cable del módem. Esperado: banner "local",
   todo sigue: comandar, imprimir, Pase, cobrar, cerrar caja. Reconectar y verificar
   que Neon tenga lo mismo (conteos de `orders`/`order_items`/`cash_register_transactions`).
2. **Luz caída con no-break:** desconectar el no-break de la pared. Igual que la 1.
3. **Servidor apagado:** esperado: modo isla, PIN funciona, borradores se guardan.
4. **Reconexión a media acción:** mandar a cocina justo cuando vuelve el internet;
   no debe duplicar comanda ni platillos.
5. **Apagado de batería:** dejar que el no-break avise; el servidor se apaga
   ordenado y al regresar la luz arranca solo (revisar el gotcha de DNS/Tailscale
   del `CLAUDE.md`: tras reinicio hay que `docker restart` los contenedores; arreglar
   eso de raíz en esta fase).

## Orden sugerido y tamaño

| Fase | Depende de | Tamaño |
|---|---|---|
| 0 · No-break + confirmar servidor | — | compra + 1 visita |
| 1 · Nunca quedarse afuera | — | chico/mediano |
| 2 · Base en el restaurante | 0 | grande (incluye ventana de migración) |
| 3 · Cobros sin internet | 2 | chico |
| 4 · Modo isla | 1 | mediano |

## Por decidir
- Confirmar el modelo del no-break con los equipos reales.
- ¿Ventana para migrar la base (restaurante cerrado, ~1–2 h)?
- ¿El dashboard también se usa desde fuera del restaurante a diario? (Con la base
  local sigue funcionando por el dominio público mientras haya internet.)
- Retención de días del PIN offline (propuesto: 7).
