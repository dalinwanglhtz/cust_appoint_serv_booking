trigger AppointmentTrigger on Appointment__c (before update, after insert, after update) {
    if (Trigger.isBefore && Trigger.isUpdate) {
        AppointmentTriggerHandler.handleBeforeUpdate(Trigger.new, Trigger.oldMap);
    } else if (Trigger.isAfter && Trigger.isInsert) {
        AppointmentTriggerHandler.handleAfterInsert(Trigger.new);
    } else if (Trigger.isAfter && Trigger.isUpdate) {
        AppointmentTriggerHandler.handleAfterUpdate(Trigger.new, Trigger.oldMap);
    }
}