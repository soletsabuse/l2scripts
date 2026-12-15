PveAgent - мост между PvE панелью и окнами Adrenaline (DLL)
============================================================

ГОТОВАЯ DLL УЖЕ ЛЕЖИТ В Library\plugins\PveAgent.dll (собрана Free Pascal'ем,
Delphi не нужна). Включи её в меню Plugins ОДНОГО окна бота - и всё:
  - в панели (секция Windows слева) видны все окна Adrenaline;
  - кнопкой из панели запускаешь pve.txt в любом окне / останавливаешь скрипт;
  - сама DLL ничего не автозапускает, только исполняет твои клики;
  - в отличие от winagent.txt НЕ занимает слот скрипта: в её окне pve.txt
    может фармить как обычно.

ВАЖНО: включай только ОДИН мост - либо PveAgent.dll, либо winagent.txt,
иначе команды панели будут исполняться дважды.

Протокол:
  Library\PvePanel\agent.json - список окон, пишется раз в секунду
  Library\PvePanel\agent.cmd  - команда панели: seq|start|hwnd или seq|stop|hwnd

Пересборка:
  fpc\build.bat (Free Pascal 3.2.2, ставится: winget install FreePascal.FreePascalCompiler)
  Исходник: fpc\pveagent.lpr - там же расписаны все ABI-трюки (vtable-слоты по
  PluginAPI.pas, строки хоста, литералы с refCount=-1).
  PveAgent.dpr - то же самое под настоящую Delphi, если она когда-нибудь появится.
