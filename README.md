# apps-build

Збирач застосунків Vela (.rpk) для BandFace. Застосунок кладе код у `jobs/<id>.txt` або `jobs/<id>.zip`,
workflow збирає його через aiot-toolkit і викладає `<id>.rpk` (або `<id>.log.txt` з помилкою) у випуск `app-builds`.

Формат `.txt`: кожен файл проєкту починається рядком `=== шлях ===` (шляхи відносно `src/`).
Картинки: `=== common/x.png (base64) ===` і далі base64.
