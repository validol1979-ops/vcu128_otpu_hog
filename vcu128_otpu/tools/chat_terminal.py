import sys, time, threading, readline
from otpu_chat_eth import chat
from qwen_reuse import ReuseChat
chat.Chat = ReuseChat

def prompt(_):
    while True:
        try:
            s = input("\n> ").strip()
        except (KeyboardInterrupt,EOFError):
            print("Для выхода введите /exit")
            continue
        if s == '/exit':
            raise EOFError
        if s:
            return s

def reply(self,text,stream=sys.stdout):
    started=time.monotonic()
    done=threading.Event()
    cancel=threading.Event()
    state=['Подготовка']
    def progress():
        while not done.is_set():
            print(f"\r\033[K{state[0]} · {time.monotonic()-started:.0f} с",end='',flush=True)
            done.wait(.5)
    th=threading.Thread(target=progress,daemon=True)
    def clear():
        if not done.is_set():
            done.set()
            th.join()
            print('\r\033[K',end='',flush=True)
    def update(delta,turn):
        if delta:
            clear()
            print(delta,end='',flush=True)
        elif turn.prefill_total:
            state[0]=f"Обработка контекста {turn.prefill_tokens}/{turn.prefill_total}"
    import signal
    def interrupt(*_):
        cancel.set()
        state[0]='Остановка'
    old=signal.signal(signal.SIGINT,interrupt)
    th.start()
    try:
        ans,turn=(self.ask(text,update,cancel.is_set) if text is not None else self.resume(update,cancel.is_set))
    finally:
        clear()
        signal.signal(signal.SIGINT,old)
    print('\n'+turn.line())
    if turn.end=='max_new': print('Лимит ответа. Продолжить — /continue')
    if turn.end=='cap': print('Контекст заполнен. Начните новый диалог командой /reset')
    return ans

chat.input=prompt
chat.Chat.ask_plain=reply
def announce(*args,**kw):
    if args and str(args[0]).startswith('type a message'):
        print('Введите вопрос  ·  /reset новый диалог  ·  /continue продолжить  ·  Ctrl+C остановить ответ  ·  /exit выход')
    else:
        print(*args,**kw)
chat.print=announce
if __name__ == '__main__':
    from chat_utf8 import utf8_erase
    with utf8_erase(sys.stdin):
        chat.main()
