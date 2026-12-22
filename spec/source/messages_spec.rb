require_relative "../support/source_tree"

RSpec.describe Codegraph::Source::Frameworks::Messages do
  let(:graph) { build_graph(sources) }

  context "with a Celery task function" do
    let(:sources) { { "tasks.py" => "from celery import shared_task\n@shared_task\ndef send(): pass\ndef pay():\n    send.delay(1)\n" } }

    it "runs the function" do
      expect(targets("py:tasks.pay", :dispatches)).to eq ["py:tasks.send"]
    end
  end

  context "with a Django signal received through a decorator" do
    let(:sources) { { "tasks.py" => "from django.dispatch import Signal, receiver\npaid = Signal()\n@receiver(paid)\ndef notify(sender): pass\ndef pay():\n    paid.send(sender=None)\n" } }

    it "sends the signal to the receiver" do
      expect(targets("py:tasks.pay", :dispatches)).to eq ["py:tasks.notify"]
    end
  end

  context "with a Spring event" do
    let(:sources) { { "A.java" => "package a;\nclass Paid {}\nclass Pay {\n  ApplicationEventPublisher bus;\n  void run() { bus.publishEvent(new Paid()); }\n}\nclass Mailer {\n  @EventListener\n  void onPaid(Paid event) {}\n}\n" } }

    it "reaches the listener that takes the event" do
      expect(targets("java:a.Pay#run", :dispatches)).to eq ["java:a.Mailer#onPaid"]
    end
  end

  context "with a MediatR command" do
    let(:sources) { { "A.cs" => "namespace A;\nclass Pay : IRequest {}\nclass PayHandler : IRequestHandler<Pay> { public void Handle(Pay command, CancellationToken token) {} }\nclass Api { IMediator mediator; public void Run() { mediator.Send(new Pay()); } }\n" } }

    it "reaches the command's handler" do
      expect(targets("cs:A.Api#Run", :dispatches)).to eq ["cs:A.PayHandler#Handle"]
    end
  end

  context "with a Django signal connected by a call" do
    let(:sources) do
      {
        "shop/models.py" => "from django.db import models\nclass Order(models.Model):\n    pass\n",
        "shop/signals.py" => "from django.dispatch import Signal\nfrom shop.models import Order\npaid = Signal()\ndef notify(sender, **kw): pass\npaid.connect(notify, sender=Order)\ndef pay():\n    paid.send(sender=Order)\n"
      }
    end

    it "sends the signal to the handler, and calls it back from the model it watches" do
      expect(targets("py:shop.signals.pay", :dispatches)).to eq ["py:shop.signals.notify"]
      expect(targets("py:shop.models.Order", :callback)).to eq ["py:shop.signals.notify"]
    end
  end

  context "with a Celery task class" do
    let(:sources) { { "tasks.py" => "class Send(Task):\n    def run(self): pass\ndef pay():\n    Send.delay()\n" } }

    it "runs the class's run" do
      expect(targets("py:tasks.pay", :dispatches)).to eq ["py:tasks.Send#run"]
    end
  end

  context "with events named by strings" do
    let(:sources) do
      {
        "bus.ts" => "import { bus } from './lib';\nexport function notify() {}\nbus.on('order.paid', notify);\nbus.on('error', notify);\n",
        "mailer.ts" => "export class Mailer {\n  @OnEvent('order.paid')\n  mail() {}\n}\n",
        "pay.ts" => "import { bus } from './lib';\nexport function pay() { bus.emit('order.paid'); }\nexport function fail() { bus.emit('error'); }\n"
      }
    end

    it "reaches listeners and decorated methods" do
      expect(targets("js:pay.ts#pay", :dispatches)).to contain_exactly("js:bus.ts#notify", "js:mailer.ts#Mailer.mail")
    end

    it "ignores events every emitter has" do
      expect(targets("js:pay.ts#fail", :dispatches)).to be_empty
    end
  end

  context "with a Laravel job dispatched through itself" do
    let(:sources) { { "app/Jobs/Send.php" => "<?php\nnamespace App\\Jobs;\nclass Send { public function handle() {} }\n", "app/Pay.php" => "<?php\nnamespace App;\nuse App\\Jobs\\Send;\nclass Pay { function run() { Send::dispatch(1); } }\n" } }

    it "runs the job's handle" do
      expect(targets("php:App\\Pay#run", :dispatches)).to eq ["php:App\\Jobs\\Send#handle"]
    end
  end
end
