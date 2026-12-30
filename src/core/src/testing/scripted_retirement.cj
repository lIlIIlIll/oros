package oros.testing

import oros.io.*
import std.sync.Monitor

/**
 * 测试用单次读取的进度阶段，区分停止通知、封存结果和退役。停止到达并不允许观察结果；仅用于测试，不在 combined 生产包中。
 */
public enum RetirementStage <: ToString {
    /**
     * 绑定已构造，尚未连接宿主。
     */
    | Ready
    /**
     * 适配器已连接宿主，等待首次读取。
     */
    | Attached
    /**
     * 已接手读取，委托尚未完成。此时到达的停止通知会先被记录。
     */
    | Delegating
    /**
     * 停止通知已注册且已成功委托请求，尚未观察到停止。
     */
    | Accepted
    /**
     * 委托完成且已收到停止通知，仍未封存结果。
     */
    | Stopped
    /**
     * 结果已封存，资源仍被占用，等待者还不能观察该结果。
     */
    | Published
    /**
     * 原始请求权限已退役，资源已归还，结果可以被观察。
     */
    | Retired
    /**
     * 脚本在成功委托前终止，不能继续执行发布或退役。
     */
    | Abandoned

    /**
     * 比较脚本所处阶段，不按进度先后排序。
     * @param other 要对照的阶段。
     * @return 两者为同一阶段时为真。
     */
    public operator func ==(other: RetirementStage): Bool {
        match ((this, other)) {
            case (Ready, Ready) => true
            case (Attached, Attached) => true
            case (Delegating, Delegating) => true
            case (Accepted, Accepted) => true
            case (Stopped, Stopped) => true
            case (Published, Published) => true
            case (Retired, Retired) => true
            case (Abandoned, Abandoned) => true
            case _ => false
        }
    }

    /**
     * 判断脚本阶段是否不同。
     * @param other 要对照的阶段。
     * @return 两者为不同阶段时为真。
     */
    public operator func !=(other: RetirementStage): Bool { !(this == other) }

    /**
     * 为断言和诊断生成阶段名称。
     * @return 与对应枚举项同名的字符串。
     */
    public func toString(): String {
        match (this) {
            case Ready => "Ready"
            case Attached => "Attached"
            case Delegating => "Delegating"
            case Accepted => "Accepted"
            case Stopped => "Stopped"
            case Published => "Published"
            case Retired => "Retired"
            case Abandoned => "Abandoned"
        }
    }
}

/**
 * 表示测试脚本的阶段或调用顺序不合法，与宿主状态错误分开报告；仅用于测试，不在 combined 生产包中。
 */
public class ScriptedRetirementException <: Exception {
    /**
     * 记录脚本操作无法执行的原因。
     * @param message 测试诊断文本。
     */
    public init(message: String) { super(message) }
}

/*
 * The provider-owned authority for the scripted request. It latches the first
 * stop class and refuses every later one, which is what the host arbitration
 * expects from a bounded, non-allocating implementation.
 */
class ScriptedRetirementAuthority <: RequestAuthority {
    private let gate = Monitor()
    private var latched: ?IOErrorKind = None

    public func install(initialStop: Option<IOErrorKind>): Unit {
        synchronized(gate) {
            if (latched.isNone()) { latched = initialStop }
        }
    }

    public func offerStop(kind: IOErrorKind): Bool {
        synchronized(gate) {
            if (latched.isSome()) { return false }
            latched = kind
            true
        }
    }
}

/**
 * 仅供测试的单次读取绑定，通过真实 ProviderHost 将停止、迟到发布和退役分开驱动。后续读取以 Other 作为脚本耗尽候选错误交由宿主仲裁，不冒充 EOF；仅用于测试，不在 combined 生产包中。
 */
public class ScriptedRetirementBinding <: ProviderBinding {
    private let gate = Monitor()
    private let prefix: Array<Byte>
    private var authorityValue: Option<ScriptedRetirementAuthority> = None
    @When[test]
    private var nextAttachFailure: Option<Error> = None
    private var stageValue = RetirementStage.Ready
    private var observedStopValue: Option<StopState> = None
    private var stopNotificationsValue: Int64 = 0
    private var stopKindValue: Int32 = 0
    private var ordinaryValue: Int64 = 0
    private var closesValue: Int64 = 0
    private var shutdownsValue: Int64 = 0
    private var publishedPrefixValue: Int64 = 0
    private var hostValue: Option<ProviderHost> = None
    private var admissionValue: Option<Admission> = None
    private var destinationValue: Option<Array<Byte>> = None
    /* The capacity the host admitted this read with; the borrow bound. */
    private var capacityValue: Int64 = 0
    private var stopContextValue: Option<StopContext> = None
    private var stopTokenValue: Option<RegistrationToken> = None
    /* One-shot claims: each edge is taken at most once, before it runs. */
    private var publishing = false
    private var retiring = false
    private var publishClaimRejectionsValue: Int64 = 0
    private var retireClaimRejectionsValue: Int64 = 0
    /*
     * A one-shot test seam run while an edge holds its claim and before that
     * edge does anything irreversible. It lets a test hold one attempt inside
     * the claim so a competing attempt is refused there deterministically, and
     * it lets a test make the edge fail before it commits anything.
     */
    private var claimBarrier: Option<() -> Unit> = None
    private var beforeDelegate: Option<() -> Unit> = None
    /*
     * The exhausted settlement's own seam, run after admission and immediately
     * before the host is asked. It is separate from the edge barrier so no
     * caller can reach a spent request through the publish/retire contract.
     */
    private var beforeDecisionBarrier: Option<() -> Unit> = None

    /**
     * 复制用于迟到交付的数据，此后修改原数组不影响脚本。
     * @param prefix 停止后准备写入借用目标的字节前缀，可为空。
     */
    public init(prefix: Array<Byte>) { this.prefix = prefix.clone() }

    /**
     * 查看最近完成的阶段转换。
     * @return 当前阶段快照，不阻塞等待下一阶段。
     */
    public prop stage: RetirementStage { get() { synchronized(gate) { stageValue } } }

    /**
     * 保留提供方首次收到的停止状态，后续通知不覆盖。
     * @return 首次回调读取的停止状态，尚未收到时为 None。
     */
    public prop observedStop: Option<StopState> { get() { synchronized(gate) { observedStopValue } } }

    /**
     * 统计提供方实际收到的停止通知。
     * @return 累计回调次数，包含重复通知。
     */
    public prop stopNotifications: Int64 { get() { synchronized(gate) { stopNotificationsValue } } }

    /**
     * 统计实际派发给此脚本的顺序读请求。
     * @return 包括脚本耗尽后读取在内的调用次数。
     */
    public prop ordinaryRequests: Int64 { get() { synchronized(gate) { ordinaryValue } } }

    /**
     * 统计宿主派发给适配器的关闭请求。
     * @return 处理 Close 请求的累计次数。
     */
    public prop closeInvocations: Int64 { get() { synchronized(gate) { closesValue } } }

    /**
     * 统计适配器从宿主分离时收到的停机调用。
     * @return 适配器 shutdown 的累计调用次数。
     */
    public prop shutdowns: Int64 { get() { synchronized(gate) { shutdownsValue } } }

    /**
     * 记录迟到发布时交付给借用目标的进度。
     * @return 封存的前缀字节数，发布前为零。
     */
    public prop publishedPrefix: Int64 { get() { synchronized(gate) { publishedPrefixValue } } }

    /**
     * 记录宿主为脚本首次读取批准的借用上限。
     * @return 接纳的字节容量，可能小于目标数组长度，读取前为零。
     */
    public prop admittedCapacity: Int64 { get() { synchronized(gate) { capacityValue } } }

    /**
     * 统计两个发布者争用同一次发布的情况。
     * @return 因其他调用正在发布而遭拒的次数，不含单纯阶段错误。
     */
    public prop publishClaimRejections: Int64 {
        get() { synchronized(gate) { publishClaimRejectionsValue } }
    }

    /**
     * 统计两个调用者争用同一次退役的情况。
     * @return 因其他调用正在退役而遭拒的次数，不含单纯阶段错误。
     */
    public prop retireClaimRejections: Int64 {
        get() { synchronized(gate) { retireClaimRejectionsValue } }
    }

    /**
     * 检查脚本当前是否保存宿主引用。
     * @return 从绑定到释放宿主引用之间为真。
     */
    public prop hostHeld: Bool { get() { synchronized(gate) { hostValue.isSome() } } }

    /**
     * 检查提供方是否仍持有读取目标。
     * @return 仍借用调用方数组时为真，单独封存结果不会解除借用。
     */
    public prop borrowHeld: Bool { get() { synchronized(gate) { destinationValue.isSome() } } }

    /**
     * 给下一次发布或退役设置一次性屏障。回调抛错时原错传播，释放本次独占权，原操作可重试。
     * @param barrier 取得独占权后、注销通知或修改借用与宿主状态之前在锁外执行的动作。
     * @throws ScriptedRetirementException 已有尚未使用的屏障。
     */
    public func armClaimBarrier(barrier: () -> Unit): Unit {
        synchronized(gate) {
            if (claimBarrier.isSome()) {
                throw ScriptedRetirementException("A claim barrier is already armed")
            }
            claimBarrier = Some(barrier)
        }
    }

    /**
     * 在首次读取前设置一次性动作。若动作抛错，脚本撤销注册并将原错交给宿主仲裁。
     * @param action 注册停止通知后、调用宿主委托前在锁外执行的动作。
     * @throws ScriptedRetirementException 已开始读取或已设置该动作。
     */
    public func armBeforeDelegate(action: () -> Unit): Unit {
        synchronized(gate) {
            if ((stageValue != RetirementStage.Ready && stageValue != RetirementStage.Attached) ||
                beforeDelegate.isSome()) {
                throw ScriptedRetirementException("The pre-delegation action must be armed once before the first read")
            }
            beforeDelegate = Some(action)
        }
    }

    /**
     * 在脚本耗尽后的下一次读取仲裁前设置一次性屏障。屏障抛错时以该错误代替默认候选，仍由宿主决定结果。
     * @param barrier 接纳后、调用 decideBeforeDelegation 前执行的动作。
     * @throws ScriptedRetirementException 已设置尚未使用的仲裁屏障。
     */
    public func armBeforeDecision(barrier: () -> Unit): Unit {
        synchronized(gate) {
            if (beforeDecisionBarrier.isSome()) {
                throw ScriptedRetirementException("A before-decision barrier is already armed")
            }
            beforeDecisionBarrier = Some(barrier)
        }
    }

    /* Runs and clears the armed barrier. Called under no lock, claim held. */
    private func runClaimBarrier(): Unit {
        let barrier = synchronized(gate) {
            let armed = claimBarrier
            claimBarrier = None
            armed
        }
        if (let Some(action) <- barrier) { action() }
    }

    @When[test]
    func failNextAdapterAllocationForTest(failure: Error): Unit {
        synchronized(gate) { nextAttachFailure = Some(failure) }
    }

    @When[test]
    private func createAdapter(host: ProviderHost): ScriptedRetirementAdapter {
        if (let Some(error) <- nextAttachFailure) { nextAttachFailure = None; throw error }
        ScriptedRetirementAdapter(host, this)
    }

    @When[!test]
    private func createAdapter(host: ProviderHost): ScriptedRetirementAdapter {
        ScriptedRetirementAdapter(host, this)
    }

    /**
     * 将本脚本一次性连接到宿主，成功后进入 Attached。
     * @param host 接纳、委托和发布请求所用的宿主。
     * @return 供宿主派发请求和通知停机的适配器。
     * @throws ScriptedRetirementException 脚本已绑定或不在 Ready 阶段。
     */
    public func attach(host: ProviderHost): AttachedProvider {
        synchronized(gate) {
            if (stageValue != RetirementStage.Ready || hostValue.isSome()) {
                throw ScriptedRetirementException("A scripted binding attaches once")
            }
            let adapter = createAdapter(host)
            hostValue = Some(host)
            stageValue = RetirementStage.Attached
            gate.notifyAll()
            adapter
        }
    }

    /*
     * A notification says the stop reached this provider. It is recorded, not
     * acted on: no publish, no unregister and no throw from a callback. A
     * repeated delivery never rewrites the class the first one latched.
     */
    private func noteStop(context: StopContext): Unit {
        let state = context.state()
        synchronized(gate) {
            stopNotificationsValue++
            if (observedStopValue.isNone()) {
                observedStopValue = Some(state)
                stopKindValue = match (state.kind) {
                    case Some(kind) => kind.statusCode
                    case None => IOErrorKind.Cancelled.statusCode
                }
            }
            /*
             * `Stopped` is only public once the registration is installed and
             * the host really owns the request. A stop delivered inside
             * `register` is latched here and promoted by `beginRead`, so waiting
             * for `Stopped` can never race a missing delegation.
             */
            if (stageValue == RetirementStage.Accepted) {
                stageValue = RetirementStage.Stopped
            }
            gate.notifyAll()
        }
    }

    /*
     * Takes the request and delegates it. The stage becomes `Accepted` only
     * after the notification is registered and `delegate` returned.
     *
     * Before delegation, a failure unregisters any acquired token and settles
     * the original error through the host's pre-delegation decision.
     */
    func beginRead(host: ProviderHost, admitted: AdmittedRequest, destination: Array<Byte>,
        capacity: Int64): Unit {
        var claimed = false
        synchronized(gate) {
            ordinaryValue++
            if (stageValue == RetirementStage.Attached) {
                claimed = true
                admissionValue = Some(admitted.admission)
                destinationValue = Some(destination)
                capacityValue = capacity
                stageValue = RetirementStage.Delegating
                gate.notifyAll()
            }
        }
        if (!claimed) {
            /* The script is spent; the host decides between this and a stop. */
            settleExhausted(host, admitted.admission)
            return
        }
        let context = admitted.context.stop
        synchronized(gate) { stopContextValue = Some(context) }
        var token: Option<RegistrationToken> = None
        let authority = try {
            let prepared = ScriptedRetirementAuthority()
            token = Some(context.register({ => noteStop(context) }))
            let action = synchronized(gate) {
                let armed = beforeDelegate
                beforeDelegate = None
                armed
            }
            if (let Some(run) <- action) { run() }
            host.delegate(admitted.admission, prepared)
            prepared
        } catch (e: Exception) {
            abandonRead(host, admitted.admission, context, token, Completion(0, raised: Some(e)))
            return
        } catch (e: Error) {
            abandonRead(host, admitted.admission, context, token, Completion(0, raisedError: Some(e)))
            return
        }
        synchronized(gate) {
            authorityValue = Some(authority)
            stopTokenValue = token
            /* A stop latched during register or before delegation is promoted here. */
            stageValue = if (observedStopValue.isSome()) { RetirementStage.Stopped } else { RetirementStage.Accepted }
            gate.notifyAll()
        }
    }

    private func abandonRead(host: ProviderHost, admission: Admission, context: StopContext,
        token: Option<RegistrationToken>, candidate: Completion): Unit {
        if (let Some(registration) <- token) { context.unregister(registration) }
        synchronized(gate) {
            beforeDelegate = None
            hostValue = None
            admissionValue = None
            destinationValue = None
            stopContextValue = None
        }
        host.publish(admission, host.decideBeforeDelegation(admission, candidate), true)
        synchronized(gate) {
            stageValue = RetirementStage.Abandoned
            gate.notifyAll()
        }
    }

    /**
     * 在 Stopped 阶段注销通知，将前缀写入借用数组，并以首次停止原因封存结果。此时不释放资源，仍须调用 retire。
     * @return 实际提交字节数，为脚本长度、获准容量与目标数组长度的最小值。
     * @throws ScriptedRetirementException 阶段不符或已有发布者正在执行。
     */
    public func publishLate(): Int64 {
        var context: Option<StopContext> = None
        var token: Option<RegistrationToken> = None
        var host: Option<ProviderHost> = None
        var admission: Option<Admission> = None
        var destination: Option<Array<Byte>> = None
        var capacity: Int64 = 0
        var kind: Int32 = 0
        synchronized(gate) {
            /*
             * The claim is tested before the stage, so a concurrent attempt is
             * refused because the edge is already claimed — not because it
             * observed a stage the winner has not committed yet.
             */
            if (publishing) {
                publishClaimRejectionsValue++
                throw ScriptedRetirementException("publishLate is already running")
            }
            if (stageValue != RetirementStage.Stopped) {
                throw ScriptedRetirementException("publishLate requires a delivered stop notification")
            }
            publishing = true
            context = stopContextValue
            token = stopTokenValue
            host = hostValue
            admission = admissionValue
            destination = destinationValue
            capacity = capacityValue
            kind = stopKindValue
        }
        /*
         * Barrier first: nothing above this line has changed the registration,
         * the borrow or the record, so a throwing barrier is fully recoverable.
         */
        try {
            runClaimBarrier()
        } catch (e: Exception) {
            releasePublishClaim()
            throw e
        } catch (e: Error) {
            releasePublishClaim()
            throw e
        }
        /* The notification is retired before the record is sealed. */
        synchronized(gate) { stopTokenValue = None }
        if (let Some(stop) <- context) {
            if (let Some(registration) <- token) { stop.unregister(registration) }
        }
        /*
         * Only the admitted capacity and the array the host handed over bound
         * this write: a script longer than the admission never exceeds either.
         */
        let committed = copyPrefix(destination.getOrThrow(), capacity)
        host.getOrThrow().publish(admission.getOrThrow(),
            Completion(kind, transferred: committed), true)
        synchronized(gate) {
            publishing = false
            stageValue = RetirementStage.Published
            publishedPrefixValue = committed
            gate.notifyAll()
        }
        committed
    }

    /**
     * 在 Published 阶段解除目标借用和宿主引用，调用 authorityRetired 归还资源并使结果可见。
     * @throws ScriptedRetirementException 尚未封存、已退役或另一个调用正在退役。
     */
    public func retire(): Unit {
        var host: Option<ProviderHost> = None
        var admission: Option<Admission> = None
        synchronized(gate) {
            /* Same ordering as `publishLate`, or a claim race is misattributed. */
            if (retiring) {
                retireClaimRejectionsValue++
                throw ScriptedRetirementException("retire is already running")
            }
            if (stageValue != RetirementStage.Published) {
                throw ScriptedRetirementException("retire requires a sealed result")
            }
            retiring = true
            host = hostValue
            admission = admissionValue
        }
        try {
            runClaimBarrier()
        } catch (e: Exception) {
            releaseRetireClaim()
            throw e
        } catch (e: Error) {
            releaseRetireClaim()
            throw e
        }
        synchronized(gate) {
            authorityValue = None
            hostValue = None
            admissionValue = None
            destinationValue = None
            stopContextValue = None
        }
        host.getOrThrow().authorityRetired(admission.getOrThrow())
        synchronized(gate) {
            retiring = false
            stageValue = RetirementStage.Retired
            gate.notifyAll()
        }
    }

    private func releasePublishClaim(): Unit {
        synchronized(gate) {
            publishing = false
            gate.notifyAll()
        }
    }

    private func releaseRetireClaim(): Unit {
        synchronized(gate) {
            retiring = false
            gate.notifyAll()
        }
    }

    private func copyPrefix(destination: Array<Byte>, capacity: Int64): Int64 {
        var limit = destination.size
        if (capacity < limit) { limit = capacity }
        if (prefix.size < limit) { limit = prefix.size }
        var delivered: Int64 = 0
        while (delivered < limit) {
            destination[delivered] = prefix[delivered]
            delivered++
        }
        delivered
    }

    /**
     * 阻塞等待阶段到达，正常序列中已越过目标时立即返回。脚本的推进须由其他调用完成。
     * @param expected 目标阶段，允许显式等待 Abandoned。
     * @throws ScriptedRetirementException 脚本已放弃而目标不是 Abandoned，或成功委托后仍要求等待放弃。
     */
    public func awaitStage(expected: RetirementStage): Unit {
        synchronized(gate) {
            while (true) {
                if (stageValue == expected) { return }
                if (stageValue == RetirementStage.Abandoned) {
                    throw ScriptedRetirementException("The script was abandoned before ${expected}")
                }
                if (!canStillReach(expected)) {
                    /* Cannot happen; reaching it would be a contract bug. */
                    if (expected == RetirementStage.Abandoned) {
                        throw ScriptedRetirementException(
                            "Abandoned is unreachable from ${stageValue}")
                    }
                    /* A stage already passed is a valid observation. */
                    return
                }
                gate.wait()
            }
        }
    }

    /*
     * `Abandoned` is only reachable before a request is owned, so a script that
     * already stopped, sealed or retired can never reach it.
     */
    private func canStillReach(expected: RetirementStage): Bool {
        let current = rank(stageValue)
        let target = rank(expected)
        if (target == rank(RetirementStage.Abandoned)) {
            return current <= rank(RetirementStage.Delegating)
        }
        current < target
    }

    private func rank(stage: RetirementStage): Int64 {
        match (stage) {
            case Ready => 0
            case Attached => 1
            case Delegating => 2
            case Accepted => 3
            case Stopped => 4
            case Published => 5
            case Retired => 6
            case Abandoned => 7
        }
    }

    /*
     * The script is spent. The candidate failure is settled by the host so a
     * stop that already won remains the published result.
     */
    private func settleExhausted(host: ProviderHost, admission: Admission): Unit {
        var candidate = Completion(IOErrorKind.Other.statusCode, transferred: 0)
        /* A seam failure becomes the candidate; it never escapes `invoke`. */
        var seamFailure: Option<Exception> = None
        var seamProgramFailure: Option<Error> = None
        let armed = synchronized(gate) {
            let pending = beforeDecisionBarrier
            beforeDecisionBarrier = None
            pending
        }
        if (let Some(action) <- armed) {
            try {
                action()
            } catch (e: Exception) {
                seamFailure = Some(e)
            } catch (e: Error) {
                seamProgramFailure = Some(e)
            }
            if (let Some(e) <- seamFailure) { candidate = Completion(0, raised: Some(e)) }
            if (let Some(e) <- seamProgramFailure) { candidate = Completion(0, raisedError: Some(e)) }
        }
        let chosen = host.decideBeforeDelegation(admission, candidate)
        host.publish(admission, chosen, true)
    }

    func close(host: ProviderHost, admission: Admission): Unit {
        synchronized(gate) { closesValue++ }
        host.publish(admission, Completion(0), true)
    }

    /*
     * A request this script does not model is refused as a provider fault
     * rather than reported as a successful operation.
     */
    func refuseUnscripted(host: ProviderHost, admission: Admission): Unit {
        let chosen = host.decideBeforeDelegation(admission,
            Completion(IOErrorKind.Other.statusCode, transferred: 0))
        host.publish(admission, chosen, true)
    }

    /*
     * The adapter is detached. A binding that never owned a request has no
     * other edge to reach, so it becomes terminal here: the host reference and
     * the borrow go, and any waiter is woken with a definite state.
     */
    func noteShutdown(): Unit {
        synchronized(gate) {
            shutdownsValue++
            beforeDelegate = None
            beforeDecisionBarrier = None
            claimBarrier = None
            if (stageValue == RetirementStage.Ready || stageValue == RetirementStage.Attached) {
                stageValue = RetirementStage.Abandoned
                hostValue = None
                admissionValue = None
                destinationValue = None
                stopContextValue = None
            }
            gate.notifyAll()
        }
    }
}

class ScriptedRetirementAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: ScriptedRetirementBinding

    init(host: ProviderHost, owner: ScriptedRetirementBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            /*
             * The admitted capacity, not the array length, is the borrow bound:
             * a caller may hand a larger array than it let the host admit.
             */
            case ReadSeq(destination, capacity) =>
                owner.beginRead(host, admitted, destination, capacity)
            case Close => owner.close(host, admitted.admission)
            case _ => owner.refuseUnscripted(host, admitted.admission)
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

/**
 * 构造用于迟到读取测试的流能力声明，只允许顺序读和关闭；仅用于测试，不在 combined 生产包中。
 * @param payloadBytes 单次读取允许接纳的最大载荷字节数。
 * @return 带指定载荷上限及 4096 字节原生上限的能力集。
 */
public func scriptedRetirementCapabilities(payloadBytes: Int64): CapabilitySet {
    CapabilitySet(CapabilitySet.StreamReadOperations, payloadBytes, 4096)
}
