# Plan: terminal Mercado Pago integrada para pedidos para llevar

Estado: **pendiente, no se ha empezado** (plan del 14 de diciembre de 2026).

## Objetivo

Una terminal Point **fija en caja** que reciba el monto desde el iPad al cobrar un
pedido para llevar: nadie teclea el monto y el pago queda ligado solo a la orden
(método, propina, id de cobro). Si algo falla, se cobra **como hoy**: capturar
"Terminal" a mano en el POS y cobrar en otra terminal suelta.

Solo pedidos para llevar tomados en el POS. Mesas y pedidos web (Stripe) no cambian.

## Lo que ya sabemos (verificado el 14 dic 2026)

- **Cuenta correcta de Mercado Pago:** `FGAFHDCBE67380` (user id `3303925845`).
  Es la dueña de la terminal actual (Point Smart, serie `N950NCC704031237`) y
  tiene una caja `Caja principal` (pos id `128474340`, store `75404229`).
  Su token está en `api-server/.env`. **El `.env` de la raíz y el servidor de prod
  siguen con el token de `CHAVA_ME`** (cuenta personal, sin cobros de terminal):
  hay que cambiarlos.
- **Permiso de Point activado (14 dic 2026):** `GET /terminals/v1/list` (API nueva)
  ve DOS terminales, ambas en `STANDALONE`, en la `Caja principal`:
  - `NEWLAND_N950__N950NCC704031237`: la que se usa (250 cobros en 90 días).
  - `PAX_A910__SMARTPOS1490612051`: sin cobros en 90 días. Candidata a terminal
    fija (modo PDV) sin comprar otra.
  La API legacy (`/point/integration-api/devices`) sigue en 403; no importa, no se usa.
  `GET /v1/payments/search` funciona.
- **Cada cobro de terminal** se identifica con `point_of_interaction.type = "POINT"`
  y trae `device.serial_number`, monto, crédito/débito, marca, últimos 4,
  `fee_details` (comisión), `net_received_amount` y `status` (aprobado/rechazado).
- **Integración vieja = no reutilizable tal cual:** `app/api/mercadopago/*`
  (dashboard Next) usa la API legacy de Point (`payment-intents`), que Mercado Pago
  está reemplazando por la **API de Orders**, y la usaba el POS web que ya se
  borró. Sí se reusa el schema: `orders.mercadopago_payment_id`,
  `orders.mercadopago_payment_intent_id`, la tabla `mercadopago_devices` y el método
  de pago `terminal_mercadopago` (ya lo entienden corte, Caja y reportes).

## Diseño

### Flujo feliz
1. En `PaymentView` de un pedido para llevar, botón **"Cobrar en terminal"**.
2. iPad → `POST /api/terminal/charge {orderId, amount, tip?}` (api-server).
3. api-server → `POST https://api.mercadopago.com/v1/orders` (tipo `point`,
   terminal fija, `external_reference = orderId`, header `X-Idempotency-Key`),
   guarda el id del cobro en `orders.mercadopago_payment_intent_id`.
4. La terminal muestra el monto; el cliente paga.
5. Webhook de Mercado Pago (mover al api-server) → marca la orden pagada con el
   mismo camino que `POST /orders/:id/pay` (`paymentMethod = terminal_mercadopago`,
   transacción `sale` en caja, auditoría `order.paid`) y emite `order:paid`.
6. El iPad, que esperaba en "Esperando terminal…", cierra el cobro con el evento de
   socket. Respaldo: poll de `GET /api/terminal/charge/:id` cada 3 s.

### Fallas: siempre se puede cobrar a mano
- "Capturar manual" (el flujo actual) **siempre visible**, no solo cuando falla.
- Rechazo, cancelación en la terminal, error de red o ~2 min sin respuesta →
  el iPad ofrece "Reintentar" o "Capturar manual".
- **Nunca cobrar doble:** antes de permitir lo manual sobre un cobro integrado
  abierto, el api-server lo **cancela** en Mercado Pago (`POST /v1/orders/:id/cancel`)
  y confirma que quedó cancelado y no pagado. Si en ese momento resulta pagado,
  se marca pagado y no se ofrece lo manual.
- Un cobro integrado que llega pagado DESPUÉS de capturar manual → no tocar la
  orden; registrarlo en auditoría y avisar en el Corte como "cobro duplicado,
  devolver".
- Sin internet o Mercado Pago caído = la terminal fija no sirve; se usa la suelta.

### Terminales
- **Fija en caja:** modo **PDV** (`PATCH /terminals/v1/setup`). En PDV ya no
  deja cobrar a mano: solo lo que manda el sistema.
- **Suelta:** se queda en STANDALONE para cobros manuales (mesas, fallas).
- Qué terminal es la fija: fila en `mercadopago_devices` (o ajuste en el iPad).

### Propina
Si se cobra con propina, mandar `amount = subtotal + propina` y guardar `tip` con
`tipPaymentMethod = terminal_mercadopago`, igual que hoy.

## Fases

1. **Credenciales:** activar Point en la app de Mercado Pago, token correcto en los
   dos `.env` y en prod, confirmar que `GET /terminals/v1/list` ve las dos terminales.
2. **api-server:** `lib/mercadopagoPoint.ts` (crear / consultar / cancelar orden),
   rutas `routes/terminal.ts`, webhook en el api-server con validación de firma
   (`MERCADOPAGO_WEBHOOK_SECRET`). Probar con una orden de $1 y devolverla.
3. **iPad:** botón y pantalla "Esperando terminal…" en `PaymentView` (solo para
   llevar), con estados claros (enviado / esperando / rechazado / pagado) y
   el fallback manual.
4. **Opcional, cuadre al cerrar caja:** comparar los cobros de terminal
   (`/v1/payments/search` por rango de la caja, solo aprobados) contra lo que el POS
   registró como tarjeta y mostrar la diferencia en el Corte y en su ticket. Es lo
   que más valor tiene de "resumen de terminal": Mercado Pago no tiene endpoint del
   resumen que imprime la terminal, pero son los mismos cobros. Antes de
   construirlo, correr una prueba de solo lectura de 30 días para ver si de verdad
   hay diferencias.

## Por decidir
- ¿La PAX A910 (sin uso) como fija y la Newland suelta? Confirmar que la PAX funciona.
- Tiempo de espera antes de ofrecer lo manual (propuesto: 2 min).
- ¿También pedidos de mesa más adelante?

Referencia: [Endpoints de Point (MX)](https://www.mercadopago.com.mx/developers/es/reference/in-person-payments/point/overview)
