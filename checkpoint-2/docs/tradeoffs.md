# Decisiones de diseño y tradeoffs — Checkpoint 2

Igual que en el checkpoint 1, este documento registra qué decidimos, por qué y qué descartamos. En este checkpoint el sistema pasa de un nodo a un cluster de 3: casi todas las decisiones son sobre qué pasa cuando hay varios nodos y alguno se cae.

Al final hay una sección de **límites conocidos**: cosas que el sistema no resuelve y que aceptamos a conciencia.

---

## 1. Encontrar los nodos: libcluster con el DNS de Docker

**Decisión: `Cluster.Strategy.DNSPoll`.**

**Por qué:**
Con `docker compose up --scale app=3`, el DNS interno de Docker responde al nombre `app` con la IP de cada réplica. libcluster le pregunta cada 2 segundos y se conecta a las IPs nuevas. No hay que escribir la lista de nodos en ningún lado, y escalar a 4 funciona solo.

La única condición es que cada nodo se llame `levantar@<su IP>`, porque así arma los nombres libcluster. Lo resuelve `docker/entrypoint.sh`, que lee la IP del contenedor al arrancar.

**Alternativa descartada: lista fija de nodos (`Epmd`).**
Hay que conocer los nombres de antemano y no sirve si las IPs cambian o se agregan réplicas.

---

## 2. Horde para registrar y supervisar los vuelos

**Decisión: `Horde.Registry` y `Horde.DynamicSupervisor` en lugar de `Registry` y `DynamicSupervisor`.**

**Por qué:**
Cualquier nodo tiene que poder encontrar cualquier vuelo (`Horde.Registry`), y si se cae un nodo sus vuelos tienen que volver a arrancar en otro (`Horde.DynamicSupervisor`). El cambio en el código fue chico: la línea del `via` y el `start_child`.

**Lo que hay que saber de Horde: es AP.**
Su estado (qué vuelo vive en qué proceso) es un CRDT que se sincroniza entre nodos cada cierto tiempo (lo bajamos de 300 a 100 ms). Eso tiene dos consecuencias:

- Durante un instante, otro nodo no encuentra un vuelo recién creado. `FlightServer` reintenta 3 veces cada 100 ms antes de responder 404.
- Si un nodo se cae antes de contarle a los demás que arrancó un vuelo, nadie lo reinicia (ver límites).

Además, Horde reinicia el vuelo **vacío**: arranca un proceso nuevo con los datos de creación, sin las reservas. Por eso hace falta la réplica (punto 3).

**Opciones que elegimos:**
- `UniformQuorumDistribution`: un nodo aislado de la mayoría apaga sus procesos.
- `process_redistribution: :passive` (el valor por defecto): con `:active`, cuando entra un nodo Horde mueve vuelos hacia él, matándolos y arrancándolos de nuevo. Sería un failover innecesario.

---

## 3. Réplica con quórum: los asientos son CP

**Decisión: cada cambio de un vuelo se copia en 3 nodos y se confirma cuando lo guardaron 2 (W = 2). Para recuperar un vuelo se leen 2 copias (R = 2).**

**Por qué:**
Como R + W > N (2 + 2 > 3), la escritura confirmada y la lectura de recuperación siempre comparten al menos un nodo, y ese nodo tiene la última versión. Toda compra confirmada sobrevive a la caída de cualquier nodo.

**Costo:**
- Cada escritura suma una ida y vuelta de red. Las lecturas no, porque salen de la memoria del primario.
- Cada vuelo ocupa memoria en 3 nodos.
- Si se caen 2 de 3 nodos no se puede escribir (503). Es justamente la elección CP: preferimos rechazar a confirmar algo que se puede perder.

**Detalle de implementación:** `GenServer.multi_call` espera a los 3 nodos (o hasta 1 s), no al segundo que contesta. Es más simple, pero un nodo lento demora todas las escrituras hasta ese segundo.

**Alternativas descartadas:**
- Base de datos externa: resolvería la persistencia, pero saca del TP justamente el problema de distribución.
- Sin réplica: un vuelo vuelve vacío cada vez que se cae su nodo.

---

## 4. Épocas (fencing): un solo primario por vuelo

**Problema:**
Puede haber dos procesos del mismo vuelo a la vez. Por ejemplo, el viejo quedó trabado por una pausa larga, o una partición de red se curó y Horde ve los dos. Si los dos escriben, cada uno puede juntar quórum con réplicas distintas: doble venta.

**Decisión: cada copia lleva un sello `{época, versión}`.**
- La época sube cada vez que un proceso nuevo toma el vuelo. Al recuperarse, el proceso "reclama" el vuelo escribiendo su época nueva en quórum.
- Cada `ReplicaStore` rechaza escrituras con una época menor a la que ya vio (`:stale_epoch`).
- El primario viejo, al recibir ese rechazo, se detiene con `{:shutdown, :stale_epoch}`. Con ese motivo, Horde no lo reinicia.

**Costo:** un paso extra al arrancar un vuelo, no en cada escritura.

---

## 5. Dónde van las copias: rendezvous hashing

**Decisión: factor 3, elegido por hash.** Cada nodo recibe el puntaje `hash({vuelo, nodo})` y las copias van a los 3 de mayor puntaje (`Replicas.nodes_for/1`).

**Por qué:**
- Con 3 nodos son los 3. Con 4 o más, cada vuelo usa 3 y la carga se reparte.
- Todos los nodos calculan lo mismo sin hablar entre ellos.
- Cuando entra o sale un nodo, solo cambian de lugar las copias de los vuelos afectados.

**Alternativas descartadas:**
- "En todos los otros nodos": más simple con 3 fijos, pero al escalar el quórum dejaría de ser 2 de 3.
- `libring`, el hash ring que trae Horde: su `key_to_nodes/3` no da la vuelta al final del anillo. Con 3 nodos, 61 de cada 10.000 vuelos recibían 1 o 2 nodos en vez de 3, y con quórum 2 algunos no se podrían escribir nunca. Hay un test que cubre esto.

---

## 6. La recuperación no bloquea a Horde, y sin quórum el vuelo no se cae

**Decisión:** `init` devuelve enseguida y la recuperación corre en `handle_continue`. Si no hay quórum, el vuelo contesta 503 a todo y reintenta cada 1 s.

**Por qué:**
- `init` bloquea al supervisor que está arrancando el proceso, y recuperar implica hablar con otros nodos.
- Si la recuperación fallara tirando el proceso, Horde lo reiniciaría en loop hasta agotar sus reinicios.

Además, `POST /flights` responde 201 recién cuando el vuelo terminó de reclamarse en quórum. Crear un vuelo también es CP.

---

## 7. Alertas: DeltaCrdt (AP)

**Decisión: un `DeltaCrdt` (AWLWWMap) con todas las alertas, copiado en cada nodo.** Cada nodo busca coincidencias en su copia local.

**Por qué:**
Crear una alerta no depende de otros nodos, y un nodo nuevo recibe todas las que ya existían. Es la elección AP del checkpoint 1: si un aviso se pierde, no es grave.

**Costo:** una alerta tarda hasta unos 100 ms en llegar a los otros nodos. Si en ese lapso se publica un vuelo que coincide desde otro nodo, ese usuario no recibe el aviso.

**Detalle:** DeltaCrdt no sabe qué nodos existen. `CrdtNeighbours` le pasa la lista de vecinos cada vez que entra o sale un nodo, igual que hace `ClusterMembership` con Horde (sección 15).

**Alternativa descartada: quórum, como los asientos.** El costo de consistencia no se justifica para un aviso.

---

## 8. Notificaciones: SSE y `:pg`

**Decisión:** `GET /users/:id/events` deja abierta la respuesta (SSE sobre Plug). La conexión es un proceso que se anota como oyente del usuario en `:pg` (grupos de procesos, viene con Erlang). Para avisar, el `Notifier` le pide a `:pg` los pids de los oyentes y les hace `send`.

**Por qué:**
- Los avisos van en un solo sentido y son best-effort. SSE alcanza y se prueba con `curl -N`.
- El problema de fondo es encontrar el pid de la conexión del usuario, que puede estar en otro nodo. `:pg` es justo eso: una agenda de procesos por grupo, con un proceso por nodo que se sincroniza con los demás.
- Resuelve el punto 5 del checkpoint 1: el `FlightServer` ya no espera a notificar, porque `send` no espera a que el otro lea el mensaje.

**Alternativa descartada: Phoenix.PubSub.** Fue la primera versión. Por dentro usa `:pg`: le agrega nombres de topics y entrega por nodo, pero no hacía falta. Con `:pg` hay una dependencia menos y queda a la vista que un aviso es un `send` a un pid. Conviene volver a Phoenix.PubSub si en la entrega final se usa Phoenix (por ejemplo, para LiveDashboard). También se sacó un `Task.Supervisor` que mandaba los avisos en una tarea aparte: con `send` no hace falta.

**Alternativa descartada: WebSocket con Phoenix Channels.** Es bidireccional, que no hace falta, y obligaba a migrar la capa web a Phoenix.

**Límites:**
- Si el usuario no está conectado, el aviso se pierde. No hay inbox.
- Una conexión recién abierta tarda unos milisegundos en aparecer en la agenda de los otros nodos.

---

## 9. Idempotencia: reintentar siempre es seguro

**Problema:** un `:timeout` o un 503 no dicen si el pedido se aplicó. Por ejemplo, la escritura pudo llegar a una réplica sin llegar a quórum, y aparecer después en una recuperación. El cliente tiene que poder reintentar sin duplicar nada.

**Decisión:**
- `reserve`: el mismo `reservation_id` del mismo usuario no cambia nada.
- `assign_seats`: la reserva guarda el pedido. Repetir el mismo pedido devuelve los mismos asientos, aunque esa compra haya agotado el vuelo.

---

## 10. Límite de mailbox (load shedding)

**Decisión:** si un `FlightServer` tiene más de 1.000 pedidos en cola, contesta 503 enseguida en vez de atenderlos.

**Por qué:**
Un actor por vuelo atiende de a un pedido, y cada escritura espera a las réplicas. Si un vuelo muy demandado acumula cola, los últimos esperarían más que el timeout del cliente (5 s): se procesarían para nadie. Mejor fallar rápido y que reintenten.

**Costo:** en un pico, algunos clientes reciben 503 en vez de esperar.

---

## 11. Validación de entrada

**Decisión:** el módulo `Params` valida cada body y el router contesta 400 con un mensaje. Antes, un body incompleto daba 500.

Los asientos pasan por una lista blanca en vez de `String.to_atom/1`. Los átomos nunca se liberan: un cliente mandando textos distintos podía llenar la tabla de átomos y tirar la VM.

---

## 12. Plano de control aparte

**Decisión:** un servicio separado (`control/`, puerto 4001) levanta y baja contenedores con el socket de Docker.

**Por qué:** manejar contenedores no es responsabilidad del sistema de vuelos. Sirve para las demos de failover, y es la base para evaluar autoscaling en la entrega final.

**Riesgo:** el socket de Docker da control total sobre los contenedores de la máquina. Por eso el servicio escucha solo en localhost y solo acepta contenedores del servicio `app` de este proyecto.

---

## Límites conocidos

| Límite | Qué pasa | Por qué lo aceptamos |
|---|---|---|
| **Vuelo huérfano: hasta 5 s de 503** | Un vuelo puede quedar con copia en las réplicas y sin proceso en ningún nodo. Pasa si su nodo se cae antes de que Horde alcance a anunciarlo (~100 ms), y también cuando se reinicia un nodo que solo tenía copias: en el reajuste de membresía `UniformQuorumDistribution` baja el proceso y no lo vuelve a levantar (medido: ~1 de cada 2 reinicios de una réplica, sin dejar nada en el log). Mientras no tiene proceso, los nodos que guardan su copia responden 503 y los que no, 404. | Ya no es permanente: el `ReplicaKeeper` lo revive desde la copia en el próximo paso, así que el 503 dura a lo sumo 5 s (ver sección 13). Como el plazo del huérfano es de 10 s y el paso del keeper de 5 s, un cliente no llega a ver el 404: ve 503 y después el vuelo atendido. Un 404 sobre un vuelo con copias significa que el revive viene fallando desde hace 10 s. |
| **404 vs 503 depende del nodo** | Para decidir entre "no existe" (404) y "se está recuperando" (503), el nodo que atiende mira si **él** guarda una copia. Con 3 nodos y factor 3 todos son réplica de todo y siempre acierta; con más nodos que `factor`, un vuelo en recuperación da 503 en los nodos que tienen la copia y 404 en los que no. | Preguntarles a los otros nodos costaría un `multi_call` en cada 404, que es justo el pedido más fácil de inundar. |
| **Lecturas sin quórum** | `GET /flights/:id` contesta desde la memoria del primario. En una partición, un primario aislado puede devolver datos viejos. | Las escrituras sí son CP, que es lo que protege de la doble venta. |
| **Dos nodos caídos** | Con 1 de 3 nodos no se confirma nada (503). | Es la elección CP. |
| **Un `ReplicaStore` por nodo** | Todas las copias de un nodo pasan por un solo proceso, que puede ser un cuello de botella. | Alcanza para la carga del TP. Se podría partir en varios procesos o usar ETS. |
| **Nodos de diagnóstico** | Horde y la réplica cuentan cualquier nodo visible. Un `iex --remsh` común se vuelve miembro del cluster. | Para inspeccionar, conectarse con `--hidden`. |
| **Re-replicación con retardo** | Un nodo que vuelve (o uno nuevo) recibe las copias recién en el próximo paso del `ReplicaKeeper`: hasta 5 s. En ese lapso ese vuelo tiene una copia menos. | 5 s es poco frente a la caída de un segundo nodo en el mismo lapso. Bajarlo aumenta el tráfico de fondo. |

---

## 13. Re-replicación: `ReplicaKeeper` (anti-entropía)

**Problema:**
Las copias de un vuelo solo se escriben cuando el vuelo cambia. Un nodo que vuelve de una caída arranca con el `ReplicaStore` vacío y no recibe nada hasta la próxima escritura de cada vuelo. Lo mismo le pasa a un nodo nuevo que, por rendezvous hashing, pasa a ser uno de los 3 destinos de un vuelo. Mientras tanto, ese vuelo tiene una copia menos de la que debería.

**Decisión: un proceso por nodo (`ReplicaKeeper`) revisa cada 5 s las copias que guarda y reenvía las que falten.**

Para cada copia local, primero pregunta a los nodos que deberían tenerla **qué sello tienen** (solo el sello: no viaja el vuelo). Si a ninguno le falta, no escribe nada. Si a alguno le falta, recién ahí manda la copia con el mismo sello `{época, versión}`.

La escritura va a todos los destinos, no solo a los que les falta: así sigue pasando por el fencing de cada uno. Quien ya tiene esa copia la recibe como repetida y contesta `:ok` sin cambiar nada.

**En el mismo paso revive los vuelos huérfanos:** los que tienen copia acá y ningún proceso en todo el cluster (el registro de Horde es distribuido, así que una búsqueda vacía alcanza para saberlo). Arranca el `FlightServer` con los datos de la copia y ese proceso recupera el estado real leyendo de quórum, igual que en un failover.

Sin esto, un vuelo huérfano quedaba sin atención para siempre: sus datos en las tres réplicas y la API contestando 404. No es un caso de laboratorio — además de la ventana de ~100 ms al crearlo, pasa cuando se reinicia un nodo que solo tenía copias: `UniformQuorumDistribution` baja el proceso del vuelo en el reajuste de membresía y no lo vuelve a levantar. Medido en los tests multi-nodo: ~1 de cada 2 reinicios de una réplica, y sin dejar nada en el log. (En `checkpoint-kubernetes` el mismo modo de falla se evitó cambiando a `UniformDistribution`; acá se mantiene `UniformQuorumDistribution`, que es la que apaga los procesos de un nodo en minoría, y se cubre el hueco reviviendo.)

Revivir es seguro: el nombre del vuelo es único en el registro distribuido, así que dos nodos que lo intenten a la vez no crean dos primarios (el segundo recibe `{:already_started, pid}`). Y si el vuelo estaba vivo pero sin registrar por un instante, el que gana el nombre se queda y el otro se retira.

**El que pierde el nombre se retira solo.** El `Horde.Registry` puede perder la entrada de un proceso que sigue vivo cuando se reconecta un nodo (lo midió el issue #9: el registro contesta vacío y el `Horde.DynamicSupervisor` sí tiene el pid). Ese proceso queda inalcanzable, el keeper levanta un primario nuevo —que sí se registra— y el viejo quedaría colgado para siempre: el fencing solo lo retiraría si intentara escribir, y nadie puede pedirle nada. Así que cada `FlightServer` revisa cada 5 s si el registro lo sigue apuntando y, si apunta a otro proceso vivo, se detiene con `{:shutdown, :replaced}`.

Si el registro contesta **vacío** no se retira: puede ser el único vivo, y apagarlo dejaría el vuelo sin nadie hasta el próximo paso del keeper. La causa de raíz (que el registro pierda entradas) sigue siendo del lado de Horde.

**Por qué es seguro por construcción:**
- Solo reenvía copias que ya están confirmadas, sin cambiar el sello. No es un cambio del vuelo.
- El `ReplicaStore` de destino aplica fencing: si ya vio una época más nueva, rechaza con `:stale_epoch` y el keeper descarta esa copia. No puede pisar nada.
- No reemplaza al `FlightServer`: el keeper nunca escribe un estado nuevo.

**Costo:** cada 5 s, por nodo, una lectura del `ReplicaStore` local y un pedido de sellos por vuelo. Con todo completo no escribe nada: ni tráfico de vuelos, ni filas nuevas en `levantar_replication_writes_total`, ni líneas en el log.

Es a propósito que el sondeo compare sellos antes de escribir. Reenviar todo en cada paso sería más corto de escribir, pero movería cada `Flight` entero (con sus reservas) a los 3 destinos cada 5 s, y todo eso pasa por el único `ReplicaStore` de cada nodo, que ya es el cuello de botella conocido.

**Alternativa descartada: hacerlo dentro del `FlightServer`.** Cada vuelo revisaría sus propias réplicas al cambiar el cluster. Lo probamos (está en el historial) y lo sacamos: mezclaba dos responsabilidades y hacía el `FlightServer` más difícil de leer. Un proceso aparte es más simple y cubre también los vuelos cerrados, que igual necesitan su copia final completa.

---

## 14. Métricas: contadores en ETS, sin dependencias

**Decisión: un módulo propio (`Metrics`) con contadores en tablas ETS públicas y un `GET /metrics` en formato de Prometheus.** Sin `PromEx`, `Telemetry` ni `Promex`.

**Por qué:**
- El enunciado pide exponer métricas, no una librería. Con ETS alcanza y no suma dependencias.
- `:ets.update_counter` es una operación atómica que no pasa por ningún proceso: el router y cada `FlightServer` incrementan sin cuello de botella.
- Un GenServer (`Metrics`) es dueño de las tablas y calcula los gauges en cada scrape; si muere, las tablas se recrean vacías.

**Qué expone (todo por nodo):**

| Métrica | Tipo | Qué mide |
|---|---|---|
| `levantar_http_requests_total` | counter | Pedidos por método, ruta normalizada y estado |
| `levantar_http_request_duration_seconds` | summary | Latencia promedio por ruta (`_sum`/`_count`) |
| `levantar_flights_active` | gauge | Vuelos con proceso vivo en este nodo |
| `levantar_flight_mailbox_len` | gauge | Pedidos en cola por vuelo |
| `levantar_flights_closed_total` | counter | Vuelos cerrados por `sold_out` o `expired` |
| `levantar_flight_operations_total` | counter | Operaciones por vuelo, operación y resultado |
| `levantar_replicas_in_memory` | gauge | Copias en el `ReplicaStore` local |
| `levantar_nodes_connected` | gauge | Otros nodos visibles |
| `levantar_replication_writes_total` | counter | Escrituras a réplicas por resultado |

**Cardinalidad acotada:** la ruta sale de `conn.private.plug_route`, que Plug setea con los `:id` como placeholder. `/flights/AR1` y `/flights/AR2` caen en la misma serie `/flights/:id`. El `flight_id` sí es un label por vuelo: es la única serie de cardinalidad alta.

Para que esa serie no crezca sin techo, el `FlightServer` llama a `Metrics.forget_flight/1` en su `terminate/2`: cuando el vuelo se retira por fencing porque el primario pasó a otro nodo, este nodo borra sus filas (las cuenta el nodo nuevo). Prometheus trata bien que una serie desaparezca. No hace falta en los otros casos: si el proceso se cae y Horde lo reinicia acá mismo, el nuevo sigue usando las mismas filas, y si se cae el nodo las tablas se van con él.

**Una métrica no puede voltear un pedido:** entre que el proceso `Metrics` muere y el supervisor lo reinicia, las tablas no existen y `:ets` levanta `ArgumentError`. Las funciones del módulo lo atrapan y devuelven el valor neutro. Sin eso, un `FlightServer` se caería *después* de haber replicado el cambio y *sin* contestarle al cliente, que vería un error por una reserva que en realidad quedó confirmada.

**Resumen y no histograma:** un histograma con buckets requiere una tabla por bucket y un arreglo por serie. El enunciado no pide percentiles; el promedio con `rate(_sum)/rate(_count)` alcanza para ver la latencia.

**`/metrics` no se cuenta a sí mismo:** es el scrape de Prometheus, y contarlo infla el contador en cada lectura.

**Costo:** cada pedido HTTP hace dos `update_counter` atómicos. En el camino caliente es despreciable.

---

## 15. Membresía de Horde: la fija un solo nodo, y nadie sale sin plazo

**Decisión: `ClusterMembership` reemplaza a `members: :auto`.** Es un `GenServer` por nodo que le dice al `Horde.Registry` y al `Horde.DynamicSupervisor` quiénes son sus miembros, con `Horde.Cluster.set_members/2`.

**Por qué:** con `:auto`, cada nodo tiene un `Horde.NodeListener` que en cada `:nodeup` o `:nodedown` arma la lista de miembros con lo que ve **en ese instante** y llama `set_members`. Ese llamado expulsa a todo nodo que no esté en la lista, y expulsar a un miembro hace que `Horde.RegistryImpl` borre todas las claves que ese miembro registró. Al reconectar un nodo, los demás reciben su `:nodeup` en momentos distintos: el que arma la lista antes de ver a todos expulsa a un nodo **vivo**, y con él las claves de sus vuelos. El `FlightServer` sigue corriendo pero queda invisible en el registro (issue #9). Se midió en la suite: 363 expulsiones en 88 corridas, casi todas sin borrar nada porque el nodo expulsado no tenía claves, pero el mecanismo estaba ahí.

**Cómo evita la carrera:**

- **La lista es acumulativa.** Un nodo entra con su `:nodeup` y recién sale cuando llegó su `:nodedown` y pasó `membership_leave_grace_ms` (3 s) sin volver. Nunca se recalcula desde "lo que veo ahora": durante una reconexión esa vista está incompleta, y es justo lo que le pasaba a `:auto`.
- **Al fijar, se aplica la unión** de esa lista con la que Horde ya tiene, menos los vencidos. En el arranque cada nodo ve a los demás en distinto orden; sin la unión, el primero en fijar dejaría fuera a los que todavía no vio, que es la misma carrera en otro lugar.
- **Fija un solo nodo:** el de menor `phash2` entre los miembros. La membresía se propaga por CRDT, así que alcanza con que uno la fije. Se compara contra lo que Horde tiene ahora y no contra un recuerdo local, porque la lista la puede haber fijado el líder anterior: cuando el líder muere, el liderazgo migra y el nuevo tiene que poder fijar la lista sin el muerto.

**Costo:** un nodo caído de verdad queda como miembro durante el plazo. Es la misma ventana que `:auto` dejaba entre el `:nodedown` y su `set_members`, solo que acá es explícita y configurable. **El failover no se retrasa:** `Horde.DynamicSupervisor` detecta la caída por sus propios monitores y no espera a la lista de miembros. Medido con plazo de 3 s y de 500 ms, el vuelo vuelve en el otro nodo en el mismo tiempo en los dos casos, con época nueva.

**Lo que no resuelve:** que el dueño de un vuelo caiga del lado expulsado. Con el plazo, para que eso pase el `:nodedown` del dueño tendría que perderse o tardar más de 3 s, y en ese caso el `FlightServer` se retira solo si el registro apunta a otro PID (`8691bcf`). Es un caso que no se pudo reproducir; el `ReplicaKeeper` lo cubre si llega a ocurrir.

**Alternativa descartada: arreglarlo upstream en Horde.** El `NodeListener` no tiene plazo ni noción de "vista incompleta"; el arreglo sería el mismo concepto (acumular + plazo) pero dentro de Horde. No controlamos el release y el equipo no lo necesita para la entrega.

---

## Pendiente para la entrega final

| Tema | Notas |
|---|---|
| Pruebas de carga con k6 | Ver cuándo aparece el límite de mailbox |
| Inbox persistente de notificaciones | Hoy los avisos son best-effort |
| Autoscaling | Kubernetes (HPA) o extender el plano de control. Ojo: los nodos tienen estado. Hay que bajarlos de a uno y dar tiempo al `ReplicaKeeper` a completar las copias en los otros nodos (hasta 5 s). |
